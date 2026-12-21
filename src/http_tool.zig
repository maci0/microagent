//! Opt-in minimal HTTP client tool.
//!
//! Sends HTTP/HTTPS requests through `std.http.Client` with:
//! - SSRF protection via `fetch.isBlockedHost`, with an opt-in `allow_loopback`
//!   escape hatch strictly for `localhost` / `127.0.0.1` / `[::1]` while still
//!   blocking private non-loopback, link-local, and cloud metadata addresses.
//! - Header injection validation (`validateHeader`).
//! - Bounded response body reads capped at `fetch.max_allowed_bytes`.
//! - Overall request timeout via `std.Io.Select`.

const std = @import("std");
const fetch = @import("fetch.zig");
const Io = std.Io;

const max_redirects: usize = 5;
const truncated_suffix = "\n[truncated]";
const user_agent = "microagent/http_tool";

pub const Method = enum {
    GET,
    POST,
    PUT,
    DELETE,
    PATCH,
    HEAD,
};

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

pub const Request = struct {
    method: Method = .GET,
    url: []const u8,
    headers: []const Header = &.{},
    body: ?[]const u8 = null,
    max_bytes: usize = fetch.default_max_bytes,
    timeout_ms: u32 = fetch.default_timeout_ms,
    allow_loopback: bool = false,
};

/// Parses an HTTP method name case-insensitively.
pub fn parseMethod(s: []const u8) ?Method {
    if (std.ascii.eqlIgnoreCase(s, "GET")) return .GET;
    if (std.ascii.eqlIgnoreCase(s, "POST")) return .POST;
    if (std.ascii.eqlIgnoreCase(s, "PUT")) return .PUT;
    if (std.ascii.eqlIgnoreCase(s, "DELETE")) return .DELETE;
    if (std.ascii.eqlIgnoreCase(s, "PATCH")) return .PATCH;
    if (std.ascii.eqlIgnoreCase(s, "HEAD")) return .HEAD;
    return null;
}

/// Validates an HTTP header name and value to prevent CRLF / header injection.
/// Rejects empty names, whitespace/colons/control characters in names, and
/// CR/LF/NUL/control characters (other than HTAB) in values.
pub fn validateHeader(name: []const u8, value: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        if (c <= 0x20 or c >= 0x7f or c == ':') return false;
    }
    for (value) |c| {
        if (c == '\r' or c == '\n' or c == 0 or c == 0x7f) return false;
        if (c < 0x20 and c != '\t') return false;
    }
    return true;
}

fn isLoopbackHost(host: []const u8) bool {
    if (host.len == 0) return false;
    for (host) |c| {
        if (c <= 0x20 or c == 0x7f) return false;
    }
    if (std.mem.eql(u8, host, "127.0.0.1")) return true;
    if (std.mem.eql(u8, host, "[::1]") or std.mem.eql(u8, host, "::1")) return true;

    var h = host;
    while (h.len > 0 and h[h.len - 1] == '.') {
        h = h[0 .. h.len - 1];
    }
    if (h.len == 0) return false;
    return std.ascii.eqlIgnoreCase(h, "localhost");
}

fn validateUri(uri: std.Uri, allow_loopback: bool) !void {
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http") and
        !std.ascii.eqlIgnoreCase(uri.scheme, "https"))
    {
        return error.UnsupportedScheme;
    }
    const host_comp = uri.host orelse return error.InvalidUrl;
    var host_buf: [512]u8 = undefined;
    const host = host_comp.toRaw(&host_buf) catch return error.InvalidUrl;
    if (host.len == 0) return error.InvalidUrl;
    if (fetch.isBlockedHost(host)) {
        if (!(allow_loopback and isLoopbackHost(host))) {
            return error.BlockedHost;
        }
    }
}

/// Returns `true` if `url` is a valid `http://` or `https://` URL whose host is
/// not blocked by SSRF rules. When `allow_loopback` is `true`, `localhost`,
/// `127.0.0.1`, and `[::1]` are permitted while other private, link-local, and
/// metadata addresses (such as `169.254.169.254`) remain blocked.
pub fn isAllowedUrl(url: []const u8, allow_loopback: bool) bool {
    const uri = std.Uri.parse(url) catch return false;
    validateUri(uri, allow_loopback) catch return false;
    return true;
}

/// Formats an HTTP response into a compact string:
/// `"HTTP <status> (<content_type>)\n<body>[\n[truncated]]"`.
pub fn formatResponse(
    allocator: std.mem.Allocator,
    status: u16,
    content_type: []const u8,
    body: []const u8,
    truncated: bool,
) ![]u8 {
    const suffix: []const u8 = if (truncated) truncated_suffix else "";
    return std.fmt.allocPrint(allocator, "HTTP {d} ({s})\n{s}{s}", .{
        status,
        content_type,
        body,
        suffix,
    });
}

fn toStdMethod(method: Method) std.http.Method {
    return switch (method) {
        .GET => .GET,
        .POST => .POST,
        .PUT => .PUT,
        .DELETE => .DELETE,
        .PATCH => .PATCH,
        .HEAD => .HEAD,
    };
}

fn durationMs(ms: u64) Io.Timeout {
    return .{ .duration = .{ .raw = .{ .nanoseconds = ms *| std.time.ns_per_ms }, .clock = .awake } };
}

/// Sends an HTTP request with SSRF protection, header validation, bounded body
/// reads (capped at `fetch.max_allowed_bytes`), and an overall timeout.
pub noinline fn send(io: std.Io, allocator: std.mem.Allocator, req: Request) ![]u8 {
    @branchHint(.cold);

    const initial_uri = std.Uri.parse(req.url) catch return error.InvalidUrl;
    try validateUri(initial_uri, req.allow_loopback);

    for (req.headers) |h| {
        if (!validateHeader(h.name, h.value)) return error.InvalidHeader;
    }

    const limit = @min(if (req.max_bytes == 0) fetch.default_max_bytes else req.max_bytes, fetch.max_allowed_bytes);
    const timeout_ms: u64 = if (req.timeout_ms == 0) fetch.default_timeout_ms else req.timeout_ms;

    var extra_headers = try allocator.alloc(std.http.Header, req.headers.len);
    defer allocator.free(extra_headers);
    for (req.headers, 0..) |h, idx| {
        extra_headers[idx] = .{ .name = h.name, .value = h.value };
    }

    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();

    const Timed = union(enum) {
        sent: anyerror![]u8,
        expired: Io.Cancelable!void,
    };
    var slots: [2]Timed = undefined;
    var select: Io.Select(Timed) = .init(io, &slots);
    defer while (select.cancel()) |outcome| switch (outcome) {
        .sent => |res| if (res) |slice| allocator.free(slice) else |_| {},
        .expired => {},
    };

    try select.concurrent(.sent, sendInner, .{
        &client,
        allocator,
        initial_uri,
        req.method,
        extra_headers,
        req.body,
        limit,
        req.allow_loopback,
    });
    try select.concurrent(.expired, Io.Timeout.sleep, .{ durationMs(timeout_ms), io });

    return switch (try select.await()) {
        .sent => |res| res,
        .expired => error.Timeout,
    };
}

fn sendInner(
    client: *std.http.Client,
    allocator: std.mem.Allocator,
    initial_uri: std.Uri,
    initial_method: Method,
    extra_headers: []const std.http.Header,
    initial_body: ?[]const u8,
    limit: usize,
    allow_loopback: bool,
) ![]u8 {
    var current_uri = initial_uri;
    var current_method = initial_method;
    var current_body = initial_body;
    var redirect_storage: [16 * 1024]u8 = undefined;
    var aux_buf: []u8 = &redirect_storage;

    var hops: usize = 0;
    while (true) {
        var request = try client.request(toStdMethod(current_method), current_uri, .{
            .redirect_behavior = .unhandled,
            .headers = .{
                .user_agent = .{ .override = user_agent },
            },
            .extra_headers = extra_headers,
        });
        defer request.deinit();

        if (current_body) |body| {
            const mutable_body = try allocator.dupe(u8, body);
            defer allocator.free(mutable_body);
            try request.sendBodyComplete(mutable_body);
        } else {
            try request.sendBodiless();
        }

        var head_buf: [8 * 1024]u8 = undefined;
        var response = try request.receiveHead(&head_buf);

        if (response.head.status.class() == .redirect) {
            if (hops >= max_redirects) return error.TooManyRedirects;
            const loc = response.head.location orelse return error.InvalidRedirect;
            if (loc.len == 0 or loc.len > aux_buf.len) return error.InvalidRedirect;
            @memcpy(aux_buf[0..loc.len], loc);
            const next_uri = current_uri.resolveInPlace(loc.len, &aux_buf) catch return error.InvalidRedirect;
            try validateUri(next_uri, allow_loopback);
            current_uri = next_uri;
            if (response.head.status == .see_other or
                ((response.head.status == .moved_permanently or response.head.status == .found) and current_method == .POST))
            {
                current_method = .GET;
                current_body = null;
            }
            hops += 1;
            continue;
        }

        const status_code: u16 = @backingInt(response.head.status);
        const content_type: []const u8 = response.head.content_type orelse "unknown";

        var raw: std.ArrayList(u8) = .empty;
        defer raw.deinit(allocator);
        var truncated = false;

        if (current_method != .HEAD and response.head.status != .no_content and response.head.status != .not_modified) {
            var transfer: [16 * 1024]u8 = undefined;
            var decompress: std.http.Decompress = undefined;
            const reader = if (response.head.content_encoding == .identity)
                response.reader(&transfer)
            else
                try readerDecompressingCold(allocator, &response, &transfer, &decompress);

            var chunk: [8 * 1024]u8 = undefined;
            while (true) {
                const remaining = limit - raw.items.len;
                const want = @min(chunk.len, remaining + 1);
                const n = reader.readSliceShort(chunk[0..want]) catch |err| switch (err) {
                    error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
                };
                if (n == 0) break;
                if (n > remaining) {
                    try raw.appendSlice(allocator, chunk[0..remaining]);
                    truncated = true;
                    break;
                }
                try raw.appendSlice(allocator, chunk[0..n]);
            }
        }

        return formatResponse(allocator, status_code, content_type, raw.items, truncated);
    }
}

noinline fn readerDecompressingCold(
    allocator: std.mem.Allocator,
    response: *std.http.Client.Response,
    transfer: []u8,
    decompress: *std.http.Decompress,
) !*std.Io.Reader {
    @branchHint(.cold);
    const decompress_buffer = try allocator.alloc(u8, std.compress.flate.max_window_len);
    return response.readerDecompressing(transfer, decompress, decompress_buffer);
}

// ============================================================================
// Tests
// ============================================================================

test "parseMethod: case-insensitive valid and invalid methods" {
    try std.testing.expectEqual(Method.GET, parseMethod("GET").?);
    try std.testing.expectEqual(Method.GET, parseMethod("get").?);
    try std.testing.expectEqual(Method.GET, parseMethod("GeT").?);
    try std.testing.expectEqual(Method.POST, parseMethod("post").?);
    try std.testing.expectEqual(Method.PUT, parseMethod("Put").?);
    try std.testing.expectEqual(Method.DELETE, parseMethod("DELETE").?);
    try std.testing.expectEqual(Method.PATCH, parseMethod("pAtCh").?);
    try std.testing.expectEqual(Method.HEAD, parseMethod("head").?);

    try std.testing.expect(parseMethod("") == null);
    try std.testing.expect(parseMethod("OPTIONS") == null);
    try std.testing.expect(parseMethod("TRACE") == null);
    try std.testing.expect(parseMethod("GET ") == null);
    try std.testing.expect(parseMethod(" GET") == null);
}

test "validateHeader: accepts valid headers and rejects injection vectors" {
    try std.testing.expect(validateHeader("Accept", "application/json"));
    try std.testing.expect(validateHeader("X-Custom-Header", "val1;\tval2"));
    try std.testing.expect(validateHeader("X-Empty", ""));
    try std.testing.expect(validateHeader("Authorization", "Bearer token_123.abc"));

    // Empty name
    try std.testing.expect(!validateHeader("", "value"));
    // Invalid characters in name
    try std.testing.expect(!validateHeader("Bad Name", "value"));
    try std.testing.expect(!validateHeader("Bad:Name", "value"));
    try std.testing.expect(!validateHeader("Bad\rName", "value"));
    try std.testing.expect(!validateHeader("Bad\nName", "value"));
    try std.testing.expect(!validateHeader("Bad\x00Name", "value"));
    try std.testing.expect(!validateHeader("Bad\tName", "value"));
    try std.testing.expect(!validateHeader("Bad\x7fName", "value"));
    // Invalid characters in value (CRLF / NUL / control chars)
    try std.testing.expect(!validateHeader("X-Test", "ok\r\nInjected: yes"));
    try std.testing.expect(!validateHeader("X-Test", "ok\nInjected: yes"));
    try std.testing.expect(!validateHeader("X-Test", "ok\rInjected: yes"));
    try std.testing.expect(!validateHeader("X-Test", "ok\x00null"));
    try std.testing.expect(!validateHeader("X-Test", "ok\x07bell"));
    try std.testing.expect(!validateHeader("X-Test", "ok\x7fdel"));
}

test "isAllowedUrl: schemes, SSRF blocking, and loopback toggle" {
    // Public HTTP/HTTPS allowed regardless of allow_loopback
    try std.testing.expect(isAllowedUrl("https://example.com/api", false));
    try std.testing.expect(isAllowedUrl("http://example.com:8080/v1", false));
    try std.testing.expect(isAllowedUrl("HTTPS://api.github.com/repos", true));

    // Unsupported schemes and malformed URLs
    try std.testing.expect(!isAllowedUrl("file:///etc/passwd", false));
    try std.testing.expect(!isAllowedUrl("file:///etc/passwd", true));
    try std.testing.expect(!isAllowedUrl("ftp://example.com/a", false));
    try std.testing.expect(!isAllowedUrl("not a url", false));
    try std.testing.expect(!isAllowedUrl("http:///no-host", true));

    // Loopback blocked by default, allowed when allow_loopback = true
    try std.testing.expect(!isAllowedUrl("http://localhost:8080/health", false));
    try std.testing.expect(!isAllowedUrl("http://LOCALHOST/health", false));
    try std.testing.expect(!isAllowedUrl("http://127.0.0.1:3000/api", false));
    try std.testing.expect(!isAllowedUrl("http://[::1]:3000/api", false));
    try std.testing.expect(!isAllowedUrl("http://%6c%6f%63%61%6c%68%6f%73%74/", false));

    try std.testing.expect(isAllowedUrl("http://localhost:8080/health", true));
    try std.testing.expect(isAllowedUrl("http://LOCALHOST/health", true));
    try std.testing.expect(isAllowedUrl("http://127.0.0.1:3000/api", true));
    try std.testing.expect(isAllowedUrl("http://[::1]:3000/api", true));

    // Non-loopback private, link-local, and cloud metadata IPs stay blocked even with allow_loopback = true
    try std.testing.expect(!isAllowedUrl("http://169.254.169.254/latest/meta-data/", false));
    try std.testing.expect(!isAllowedUrl("http://169.254.169.254/latest/meta-data/", true));
    try std.testing.expect(!isAllowedUrl("http://10.0.0.1/admin", true));
    try std.testing.expect(!isAllowedUrl("http://192.168.1.1/", true));
    try std.testing.expect(!isAllowedUrl("http://172.16.0.1/", true));
    try std.testing.expect(!isAllowedUrl("http://0.0.0.0/", true));
    try std.testing.expect(!isAllowedUrl("https://metadata.google.internal/", true));
    try std.testing.expect(!isAllowedUrl("http://printer.local/", true));
    try std.testing.expect(!isAllowedUrl("http://[fe80::1]/", true));
    try std.testing.expect(!isAllowedUrl("http://[fc00::1]/", true));
    try std.testing.expect(!isAllowedUrl("http://[::ffff:169.254.169.254]/", true));
}

test "formatResponse: compact format with and without truncation" {
    const alloc = std.testing.allocator;

    const ok = try formatResponse(alloc, 200, "application/json", "{\"ok\":true}", false);
    defer alloc.free(ok);
    try std.testing.expectEqualStrings("HTTP 200 (application/json)\n{\"ok\":true}", ok);

    const trunc = try formatResponse(alloc, 200, "text/plain", "0123456789", true);
    defer alloc.free(trunc);
    try std.testing.expectEqualStrings("HTTP 200 (text/plain)\n0123456789\n[truncated]", trunc);

    const empty = try formatResponse(alloc, 204, "unknown", "", false);
    defer alloc.free(empty);
    try std.testing.expectEqualStrings("HTTP 204 (unknown)\n", empty);
}

test "send: rejects blocked URLs, unsupported schemes, and invalid headers" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    try std.testing.expectError(error.BlockedHost, send(io, alloc, .{
        .url = "http://127.0.0.1:8080/",
        .allow_loopback = false,
    }));
    try std.testing.expectError(error.BlockedHost, send(io, alloc, .{
        .url = "http://169.254.169.254/latest/meta-data/",
        .allow_loopback = true,
    }));
    try std.testing.expectError(error.UnsupportedScheme, send(io, alloc, .{
        .url = "file:///etc/passwd",
        .allow_loopback = true,
    }));
    try std.testing.expectError(error.InvalidHeader, send(io, alloc, .{
        .url = "http://127.0.0.1:8080/",
        .allow_loopback = true,
        .headers = &.{.{ .name = "X-Bad", .value = "a\r\nb" }},
    }));
}

test "send: local loopback HTTP server GET, POST, HEAD, 404, and truncation" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    const listen_addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const ServerTask = struct {
        fn run(s: *Io.net.Server, server_io: Io) void {
            var handled: usize = 0;
            while (handled < 4) : (handled += 1) {
                var stream = s.accept(server_io) catch return;
                defer stream.close(server_io);

                var read_buf: [2048]u8 = undefined;
                var reader = stream.reader(server_io, &read_buf);
                const req_line = reader.interface.takeDelimiter('\n') catch return orelse return;

                var saw_custom_header = false;
                var content_len: usize = 0;
                while (true) {
                    const line = reader.interface.takeDelimiter('\n') catch return orelse break;
                    const trimmed = std.mem.trimEnd(u8, line, "\r");
                    if (trimmed.len == 0) break;
                    if (std.ascii.eqlIgnoreCase(trimmed, "X-Token: secret42")) {
                        saw_custom_header = true;
                    }
                    if (std.ascii.startsWithIgnoreCase(trimmed, "content-length:")) {
                        const val = std.mem.trim(u8, trimmed["content-length:".len..], " \t");
                        content_len = std.fmt.parseInt(usize, val, 10) catch 0;
                    }
                }

                var body_buf: [256]u8 = undefined;
                var body_len: usize = 0;
                if (content_len > 0 and content_len <= body_buf.len) {
                    body_len = reader.interface.readSliceShort(body_buf[0..content_len]) catch 0;
                }

                var write_buf: [2048]u8 = undefined;
                var writer = stream.writer(server_io, &write_buf);

                if (std.mem.startsWith(u8, req_line, "POST /echo ")) {
                    if (saw_custom_header) {
                        writer.interface.print(
                            "HTTP/1.1 201 Created\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                            .{ body_len, body_buf[0..body_len] },
                        ) catch return;
                    } else {
                        writer.interface.print(
                            "HTTP/1.1 400 Bad Request\r\nContent-Type: text/plain\r\nContent-Length: 7\r\nConnection: close\r\n\r\nmissing",
                            .{},
                        ) catch return;
                    }
                } else if (std.mem.startsWith(u8, req_line, "HEAD /head ")) {
                    writer.interface.print(
                        "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 999\r\nConnection: close\r\n\r\n",
                        .{},
                    ) catch return;
                } else if (std.mem.startsWith(u8, req_line, "GET /big ")) {
                    const body = "0123456789ABCDEF";
                    writer.interface.print(
                        "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                        .{ body.len, body },
                    ) catch return;
                } else {
                    const body = "not found";
                    writer.interface.print(
                        "HTTP/1.1 404 Not Found\r\nContent-Type: text/plain\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                        .{ body.len, body },
                    ) catch return;
                }
                writer.interface.flush() catch return;
            }
        }
    };

    var thread = try std.Thread.spawn(.{}, ServerTask.run, .{ &server, io });
    defer thread.join();

    // 1. POST with custom header and JSON body
    const echo_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/echo", .{port});
    defer alloc.free(echo_url);
    const post_res = try send(io, alloc, .{
        .method = .POST,
        .url = echo_url,
        .headers = &.{.{ .name = "X-Token", .value = "secret42" }},
        .body = "{\"a\":1}",
        .allow_loopback = true,
    });
    defer alloc.free(post_res);
    try std.testing.expectEqualStrings("HTTP 201 (application/json)\n{\"a\":1}", post_res);

    // 2. HEAD returns status and content-type with empty body
    const head_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/head", .{port});
    defer alloc.free(head_url);
    const head_res = try send(io, alloc, .{
        .method = .HEAD,
        .url = head_url,
        .allow_loopback = true,
    });
    defer alloc.free(head_res);
    try std.testing.expectEqualStrings("HTTP 200 (text/plain)\n", head_res);

    // 3. Truncated GET response
    const big_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/big", .{port});
    defer alloc.free(big_url);
    const big_res = try send(io, alloc, .{
        .url = big_url,
        .max_bytes = 10,
        .allow_loopback = true,
    });
    defer alloc.free(big_res);
    try std.testing.expectEqualStrings("HTTP 200 (text/plain)\n0123456789\n[truncated]", big_res);

    // 4. Non-2xx response returned formatted
    const missing_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/missing", .{port});
    defer alloc.free(missing_url);
    const missing_res = try send(io, alloc, .{
        .url = missing_url,
        .allow_loopback = true,
    });
    defer alloc.free(missing_res);
    try std.testing.expectEqualStrings("HTTP 404 (text/plain)\nnot found", missing_res);
}
