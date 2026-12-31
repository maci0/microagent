//! Agent Client Protocol (ACP) v1: the JSON-RPC frames a client sends an
//! agent, the content blocks a prompt carries, and the updates an agent sends
//! back while it works.
//!
//! This module is the protocol boundary only. The agent loop that answers a
//! prompt lives in `main.zig`, where the model, the tools and the MCP servers
//! already are; keeping the wire shapes here lets the protocol be tested
//! without a provider or a child process.

const std = @import("std");
const mcp = @import("mcp.zig");
const chat = @import("chat.zig");

/// The only ACP major version this agent speaks. The field is an integer, not
/// a date: ACP increments it only for breaking changes.
pub const protocol_version: i64 = 1;

/// The deepest document a client frame may nest before it is refused. A
/// `std.json.Value` is built on the stack, so this is the ceiling that keeps a
/// frame from one client from being a stack overflow in the run.
const max_frame_depth: usize = 256;

/// The implementation name and version reported by `initialize`.
const agent_name = "microagent";

pub const ErrorCode = struct {
    pub const parse_error: i32 = -32700;
    pub const invalid_request: i32 = -32600;
    pub const method_not_found: i32 = -32601;
    pub const invalid_params: i32 = -32602;
    pub const internal_error: i32 = -32603;
    pub const request_cancelled: i32 = -32800;
    pub const resource_not_found: i32 = -32002;
};

/// The JSON-RPC envelope of one client frame. `id` is null for a
/// notification; an explicit JSON `null` id is kept as a value because it is
/// still a request that expects a response.
pub const Request = struct {
    id: ?std.json.Value,
    method: []const u8,
    params: ?std.json.Value,

    pub fn isNotification(self: Request) bool {
        return self.id == null;
    }
};

pub fn stringField(value: std.json.Value, key: []const u8) ![]const u8 {
    if (value != .object) return error.InvalidParams;
    const field = value.object.get(key) orelse return error.InvalidParams;
    if (field != .string or hasNul(field.string)) return error.InvalidParams;
    return field.string;
}

/// Whether `s` holds a NUL byte. Parsed JSON strings never do (`\u0000`
/// aside, which is the point of the check), so this is one scan per field;
/// counting to a cap answers the common no-NUL case with that same scan
/// rather than an early-exit search's branch per byte.
fn hasNul(s: []const u8) bool {
    return std.mem.indexOfScalar(u8, s, 0) != null;
}

fn optionalStringField(value: std.json.Value, key: []const u8) !?[]const u8 {
    if (value != .object) return error.InvalidParams;
    const field = value.object.get(key) orelse return null;
    if (field == .null) return null;
    if (field != .string or hasNul(field.string)) return error.InvalidParams;
    return field.string;
}

fn absolutePath(path: []const u8) bool {
    return path.len != 0 and std.fs.path.isAbsolute(path) and !hasNul(path);
}

/// One MCP server from `session/new`, `session/load` or `session/resume`.
/// Transport is kept so a client's `http` or `sse` entry is refused by a
/// build that advertises neither rather than silently treated as stdio.
pub const Transport = enum { stdio, http, sse };

pub const McpServer = struct {
    entry: mcp.Entry,
    transport: Transport,
};

pub const NewSession = struct {
    cwd: []const u8,
    servers: []mcp.Entry,
    system_prompt: []const u8 = "",
    additional_directories: []const []const u8 = &.{},
    /// The original entries, for a caller that needs to reject a transport
    /// this build does not speak.
    mcp_servers: []const McpServer = &.{},
};

fn parseMcpServer(allocator: std.mem.Allocator, item: std.json.Value) !McpServer {
    if (item != .object) return error.InvalidParams;
    const name = try stringField(item, "name");
    // The same name rule the config path holds a server to: the name is
    // spelled into every exposed tool name (`mcp__<server>__<tool>`) and into
    // replacement matching by name, so a name carrying the separator, a
    // slash, or a control byte would mint a tool name another server's could
    // collide with or a diagnostic could be split on. An empty name is
    // already refused above as a special case of the same rule.
    if (!mcp.validName(name)) return error.InvalidParams;
    const kind = try optionalStringField(item, "type");
    const transport: Transport = if (kind) |k| blk: {
        if (std.mem.eql(u8, k, "stdio")) break :blk .stdio;
        if (std.mem.eql(u8, k, "http")) break :blk .http;
        if (std.mem.eql(u8, k, "sse")) break :blk .sse;
        return error.InvalidParams;
    } else .stdio;

    switch (transport) {
        .stdio => {
            const command = try stringField(item, "command");
            if (command.len == 0) return error.InvalidParams;
            const args_value = item.object.get("args") orelse return error.InvalidParams;
            if (args_value != .array) return error.InvalidParams;
            const args = try allocator.alloc([]const u8, args_value.array.items.len);
            for (args_value.array.items, args) |arg, *out| {
                if (arg != .string or hasNul(arg.string)) return error.InvalidParams;
                out.* = arg.string;
            }
            var env_list: std.ArrayList([2][]const u8) = .empty;
            if (item.object.get("env")) |env_value| {
                if (env_value != .array) return error.InvalidParams;
                try env_list.ensureTotalCapacity(allocator, env_value.array.items.len);
                for (env_value.array.items) |pair| {
                    const key = try stringField(pair, "name");
                    const value = try stringField(pair, "value");
                    // The same rule the config path holds an env name to, not
                    // only the `=` a `NAME=value` line could be split on: a
                    // name a child cannot read as one variable (`A B`, `$A`,
                    // a name past the bound) is refused here as invalid
                    // params rather than handed to the child and lost. A NUL
                    // in the value ends the string at execve, so the child
                    // would run with a different environment than the params
                    // named; refuse it here, where the caller answers.
                    if (!mcp.validEnvName(key)) return error.InvalidParams;
                    if (hasNul(value)) return error.InvalidParams;
                    try env_list.append(allocator, .{ key, value });
                }
            }
            return .{
                .entry = .{ .name = name, .command = command, .args = args, .env = try env_list.toOwnedSlice(allocator) },
                .transport = .stdio,
            };
        },
        .http, .sse => {
            const url = try stringField(item, "url");
            // The same rule the config path holds a remote url to: https, or
            // http on this machine, with a host and no userinfo. Refusing it
            // here, as invalid params, beats accepting the session and then
            // skipping the server in `openRemote` with only a stderr note.
            if (!mcp.validUrl(url)) return error.InvalidParams;
            var headers: std.ArrayList([2][]const u8) = .empty;
            if (item.object.get("headers")) |header_value| {
                if (header_value != .array) return error.InvalidParams;
                try headers.ensureTotalCapacity(allocator, header_value.array.items.len);
                for (header_value.array.items) |pair| {
                    const key = try stringField(pair, "name");
                    const value = try stringField(pair, "value");
                    if (!mcp.validHeaderName(key) or !mcp.validHeaderValue(value)) return error.InvalidParams;
                    try headers.append(allocator, .{ key, value });
                }
            }
            // The existing MCP client carries one credential header. Keep the
            // first Authorization-like header there and the whole list for the
            // transport once it can send more than one.
            var key_name: []const u8 = "";
            var key_value: []const u8 = "";
            // A bearer token can use the MCP client's one-key path. Any other
            // Authorization scheme is sent verbatim from the header list,
            // because that path would prepend "Bearer " to it.
            var direct_authorization = false;
            for (headers.items) |header| {
                if (!std.ascii.eqlIgnoreCase(header[0], "authorization")) continue;
                if (std.ascii.startsWithIgnoreCase(header[1], "Bearer ")) {
                    key_name = header[0];
                    key_value = header[1]["Bearer ".len..];
                } else {
                    direct_authorization = true;
                }
                break;
            }
            if (key_name.len == 0 and !direct_authorization) {
                for (headers.items) |header| {
                    if (std.ascii.eqlIgnoreCase(header[0], "content-type") or std.ascii.eqlIgnoreCase(header[0], "accept")) continue;
                    key_name = header[0];
                    key_value = header[1];
                    break;
                }
            }
            return .{
                .entry = .{
                    .name = name,
                    .url = url,
                    .api_key_header = if (key_name.len == 0) mcp.default_key_header else key_name,
                    .api_key = key_value,
                    .headers = try headers.toOwnedSlice(allocator),
                },
                .transport = transport,
            };
        },
    }
}

/// Parses the params of `session/new`. `mcpServers` is required by the ACP
/// schema but an omitted list is read as the empty list: a client that has no
/// servers to offer should not have to send a field it does not use, and the
/// agent connects none either way.
pub fn parseNewSession(allocator: std.mem.Allocator, params: std.json.Value) !NewSession {
    if (params != .object) return error.InvalidParams;
    const cwd = try stringField(params, "cwd");
    if (!absolutePath(cwd)) return error.InvalidParams;

    var servers: std.ArrayList(mcp.Entry) = .empty;
    var full: std.ArrayList(McpServer) = .empty;
    const list = params.object.get("mcpServers");
    if (list) |l| if (l != .array) return error.InvalidParams;
    const items = if (list) |l| l.array.items else &[_]std.json.Value{};
    // Both views hold one entry per server sent; reserving their final
    // sizes here makes the parse one allocation each, not one per doubling.
    try servers.ensureTotalCapacity(allocator, items.len);
    try full.ensureTotalCapacity(allocator, items.len);
    for (items) |item| {
        const server = try parseMcpServer(allocator, item);
        try servers.append(allocator, server.entry);
        try full.append(allocator, server);
    }

    var dirs: std.ArrayList([]const u8) = .empty;
    if (params.object.get("additionalDirectories")) |dirs_value| {
        if (dirs_value != .array) return error.InvalidParams;
        try dirs.ensureTotalCapacity(allocator, dirs_value.array.items.len);
        for (dirs_value.array.items) |item| {
            if (item != .string or !absolutePath(item.string)) return error.InvalidParams;
            try dirs.append(allocator, item.string);
        }
    }

    const system_prompt = if (params.object.get("_meta")) |meta| blk: {
        if (meta != .object) break :blk "";
        const prompt = meta.object.get("microagent.dev/systemPrompt") orelse break :blk "";
        if (prompt != .string or prompt.string.len > 64 * 1024) return error.InvalidParams;
        break :blk prompt.string;
    } else "";

    return .{
        .cwd = cwd,
        .system_prompt = system_prompt,
        .servers = try servers.toOwnedSlice(allocator),
        .additional_directories = try dirs.toOwnedSlice(allocator),
        .mcp_servers = try full.toOwnedSlice(allocator),
    };
}

/// One prompt, flattened to the text this agent's OpenAI-shaped model receives.
/// ACP requires text and resource_link; embedded text resources are supported
/// too, and image/audio blocks are refused because this agent advertises
/// neither capability.
pub const Prompt = struct {
    text: []const u8,
};

/// The most flattened prompt text one `session/prompt` may carry into the
/// conversation. The frame cap bounds the wire, but a prompt is re-sent on
/// every later turn for the life of the session, so its size is a recurring
/// bill, not a one-time read: a client attaching a multi-megabyte resource
/// would be charged for it on every turn after. Past this the prompt is
/// refused rather than truncated, so a cut prompt never reads as the prompt
/// the user sent.
pub const max_prompt_bytes: usize = 32 * 1024 * 1024;

pub fn parsePrompt(allocator: std.mem.Allocator, params: std.json.Value) !Prompt {
    if (params != .object) return error.InvalidParams;
    _ = try stringField(params, "sessionId");
    const blocks = params.object.get("prompt") orelse return error.InvalidParams;
    if (blocks != .array) return error.InvalidParams;
    if (blocks.array.items.len == 0) return .{ .text = "" };
    if (blocks.array.items.len == 1) {
        const block = blocks.array.items[0];
        if (block != .object) return error.InvalidParams;
        const kind = try stringField(block, "type");
        if (std.mem.eql(u8, kind, "text")) {
            const text = try stringField(block, "text");
            if (text.len > max_prompt_bytes) return error.InvalidParams;
            return .{ .text = text };
        }
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    // Reserving the text the blocks already carry (over-counting only the
    // fixed per-resource framing) makes the parse one allocation instead
    // of doubling from empty on every block append, capped at the prompt
    // ceiling so a frame cannot reserve past what is accepted. The scan
    // only sizes the reserve; the fill below still validates every field.
    {
        var total: usize = 0;
        for (blocks.array.items) |block| {
            if (block != .object) continue;
            const kind = block.object.get("type") orelse continue;
            if (kind != .string) continue;
            if (std.mem.eql(u8, kind.string, "text")) {
                const text = block.object.get("text") orelse continue;
                if (text == .string) total +|= text.string.len;
            } else if (std.mem.eql(u8, kind.string, "resource")) {
                const resource = block.object.get("resource") orelse continue;
                if (resource != .object) continue;
                const uri = resource.object.get("uri") orelse continue;
                if (uri == .string) total +|= uri.string.len +| 32;
                if (resource.object.get("text")) |text_value| {
                    if (text_value == .string) total +|= text_value.string.len +| 1;
                }
            } else if (std.mem.eql(u8, kind.string, "resource_link")) {
                const uri = block.object.get("uri") orelse continue;
                if (uri == .string) total +|= (uri.string.len *| 2) +| 32;
            }
        }
        try out.ensureTotalCapacity(allocator, @min(total, max_prompt_bytes));
    }
    for (blocks.array.items) |block| {
        if (block != .object) return error.InvalidParams;
        const kind = try stringField(block, "type");
        if (std.mem.eql(u8, kind, "text")) {
            const text = try stringField(block, "text");
            try appendPrompt(allocator, &out, text);
            continue;
        }
        if (std.mem.eql(u8, kind, "resource_link")) {
            const uri = try stringField(block, "uri");
            const name = try optionalStringField(block, "name") orelse uri;
            // A local file link reaches the model as the path its tools can
            // open, not only as a URI it would have to translate itself, and
            // a URI carries that path percent-encoded: the escapes are read
            // back here, so `file:///tmp/caf%C3%A9.txt` reaches the model as
            // /tmp/café.txt, the name the filesystem holds, rather than as
            // the `%C3%A9` spelling that opens nothing. The URI as it was
            // sent is still spelled after it, so the two forms of one link
            // are both in front of the model.
            // A link with no escape decodes to itself: `percentDecode`
            // returns its input unchanged then, so take the path slice
            // directly rather than calling it to scan a long path and
            // learn that. The slice is still the path without `file://`,
            // which is what the guard above used to drop by falling
            // through to the whole URI.
            const shown = if (std.mem.startsWith(u8, uri, "file:///"))
                if (std.mem.indexOfScalar(u8, uri, '%') != null)
                    try chat.percentDecode(allocator, uri["file://".len..])
                else
                    uri["file://".len..]
            else
                uri;
            try appendPrompt(allocator, &out, "\n[resource: ");
            try appendPrompt(allocator, &out, name);
            try appendPrompt(allocator, &out, " (");
            try appendPrompt(allocator, &out, shown);
            if (!std.mem.eql(u8, shown, uri)) {
                try appendPrompt(allocator, &out, " from ");
                try appendPrompt(allocator, &out, uri);
            }
            try appendPrompt(allocator, &out, ")]\n");
            continue;
        }
        if (std.mem.eql(u8, kind, "resource")) {
            const resource = block.object.get("resource") orelse return error.InvalidParams;
            if (resource != .object) return error.InvalidParams;
            const uri = try stringField(resource, "uri");
            if (resource.object.get("text")) |text_value| {
                if (text_value != .string) return error.InvalidParams;
                try appendPrompt(allocator, &out, "\n[resource: ");
                try appendPrompt(allocator, &out, uri);
                try appendPrompt(allocator, &out, "]\n");
                try appendPrompt(allocator, &out, text_value.string);
                try appendPrompt(allocator, &out, "\n");
                continue;
            }
            // A blob is not text this model can read. Keep the fact that the
            // client attached it, with its URI and size, rather than spending
            // the context on base64 bytes the model cannot use.
            const blob = resource.object.get("blob") orelse return error.InvalidParams;
            if (blob != .string) return error.InvalidParams;
            try appendPrompt(allocator, &out, "\n[resource: ");
            try appendPrompt(allocator, &out, uri);
            try appendPrompt(allocator, &out, " (binary resource attached; base64 bytes omitted)]\n");
            continue;
        }
        return error.InvalidParams;
    }
    return .{ .text = try out.toOwnedSlice(allocator) };
}

fn appendPrompt(allocator: std.mem.Allocator, out: *std.ArrayList(u8), bytes: []const u8) !void {
    if (bytes.len > max_prompt_bytes -| out.items.len) return error.InvalidParams;
    try out.appendSlice(allocator, bytes);
}

/// The session capabilities this agent advertises. `load` is not one of them:
/// a conversation lives in memory for the connection, so `session/load` only
/// replays a session this connection still holds and cannot restore one from
/// a previous connection. `close` is true and idempotent, as the
/// specification asks.
const session_capabilities_json =
    \\{"close":{},"delete":{},"list":{},"resume":{}}
;

/// The operating modes this agent answers to. `auto` is the default Paseo and
/// other clients send when they have no preference; it is the same behavior as
/// `code`, which is kept as an explicit name. Neither is a permission mode:
/// the agent always runs the tools the operator enabled, and the ACP client
/// does not gate them.
pub const mode_ids_json =
    \\[{"id":"auto","name":"Auto","description":"Read, edit and run commands with the configured tools"},{"id":"code","name":"Code","description":"Read, edit and run commands with the configured tools"}]
;

/// The session modes this agent accepts, spelled the way `mode_ids_json` lists
/// them. `null` is a value outside that list: `session/set_mode` and
/// `session/set_config_option` refuse it, and a report falls back to `auto`,
/// which is what a new session starts in.
pub fn parseMode(value: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, value, "code")) return "code";
    if (std.mem.eql(u8, value, "auto")) return "auto";
    return null;
}

/// The `modes` a session advertises; `mode` is its current mode, and a mode
/// outside `parseMode`'s list falls back to `auto`.
pub fn writeModesJson(w: *std.Io.Writer, mode: []const u8) !void {
    const current = parseMode(mode) orelse "auto";
    try w.writeAll("{\"currentModeId\":\"");
    try w.writeAll(current);
    try w.writeAll("\",\"availableModes\":");
    try w.writeAll(chat.coldBytes(mode_ids_json));
    try w.writeAll("}");
}

/// The `configOptions` a session advertises. The model option is what makes an
/// ACP client's model selector show the model this session will actually call;
/// without it a client that only reads `configOptions` reports no models.
/// `models` is every id the session may switch to, empty for `model` alone.
/// `mode` is that session's current mode, so a client that set it and then
/// reads `configOptions` sees the value it set rather than the default.
pub fn writeConfigOptionsJson(w: *std.Io.Writer, model: []const u8, models: []const []const u8, mode: []const u8) !void {
    const current = parseMode(mode) orelse "auto";
    // `auto` and `code` are the modes `session/set_mode` accepts. Omitting
    // either leaves a client that reads only `configOptions` disagreeing
    // with the session's own mode.
    try w.writeAll(chat.coldBytes("[{\"id\":\"mode\",\"name\":\"Session Mode\",\"description\":\"Controls whether the agent may edit and run tools\",\"category\":\"mode\",\"type\":\"select\",\"currentValue\":\""));
    try w.writeAll(current);
    try w.writeAll(chat.coldBytes("\",\"options\":[{\"value\":\"auto\",\"name\":\"Auto\",\"description\":\"Read, edit and run commands with the configured tools\"},{\"value\":\"code\",\"name\":\"Code\",\"description\":\"Read, edit and run commands with the configured tools\"}]},{\"id\":\"model\",\"name\":\"Model\",\"description\":\"The model this session sends to the provider\",\"category\":\"model\",\"type\":\"select\",\"currentValue\":"));
    try chat.writeJsonString(w, model);
    try w.writeAll(",\"options\":[");
    const ids: []const []const u8 = if (models.len == 0) &.{model} else models;
    for (ids, 0..) |id, i| {
        if (i != 0) try w.writeAll(",");
        try w.writeAll("{\"value\":");
        try chat.writeJsonString(w, id);
        try w.writeAll(",\"name\":");
        try chat.writeJsonString(w, id);
        try w.writeAll(",\"description\":\"A model this session may switch to\"}");
    }
    try w.writeAll("]}]");
}

pub fn configOptionsResultJson(allocator: std.mem.Allocator, model: []const u8, models: []const []const u8, mode: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("{\"configOptions\":");
    try writeConfigOptionsJson(w, model, models, mode);
    try w.writeAll("}");
    return aw.toOwnedSlice();
}

pub fn sessionStateJson(allocator: std.mem.Allocator, model: []const u8, models: []const []const u8, mode: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("{\"modes\":");
    try writeModesJson(w, mode);
    try w.writeAll(",\"configOptions\":");
    try writeConfigOptionsJson(w, model, models, mode);
    try w.writeAll("}");
    return aw.toOwnedSlice();
}

/// The prompt capabilities: text, resource_link and embedded text resources.
const prompt_capabilities_json =
    \\{"image":false,"audio":false,"embeddedContext":true}
;

/// The `sessionUpdate` kind a message chunk carries. Typed, so a caller
/// cannot spell a kind the protocol does not have, and the wire spelling is
/// the tag name of the one variant it passes.
pub const MessageKind = enum { agent_message_chunk, agent_thought_chunk, user_message_chunk };

/// One tool call's lifecycle, as ACP spells it on the wire. Typed for the
/// reason `MessageKind` is, and because `pending` is load-bearing: it alone
/// selects the `tool_call` frame that carries title and arguments, so a
/// misspelling there would silently take that frame's payload off the wire.
pub const ToolStatus = enum { pending, in_progress, completed, failed };

/// A sink the agent loop writes through when it is serving ACP instead of a
/// terminal. The methods append complete JSON-RPC notifications or return
/// silently; a client that has gone away cannot make the agent loop fail a
/// tool or a turn.
pub const Sink = struct {
    ctx: *anyopaque,
    /// Visible model text, streamed as it arrives.
    content: *const fn (ctx: *anyopaque, bytes: []const u8) void,
    /// One tool call's lifecycle; `output` is the tool result for a terminal
    /// status.
    tool_call: *const fn (ctx: *anyopaque, id: []const u8, name: []const u8, args: []const u8, status: ToolStatus, output: []const u8) void,
    /// Whether the client has cancelled the active prompt.
    cancelled: *const fn (ctx: *anyopaque) bool,

    pub fn emitContent(self: Sink, bytes: []const u8) void {
        if (bytes.len == 0) return;
        self.content(self.ctx, bytes);
    }

    pub fn emitTool(self: Sink, id: []const u8, name: []const u8, args: []const u8, status: ToolStatus, output: []const u8) void {
        self.tool_call(self.ctx, id, name, args, status, output);
    }

    pub fn isCancelled(self: Sink) bool {
        return self.cancelled(self.ctx);
    }
};

/// Writes a JSON-RPC result line. `result_json` is a complete JSON value.
pub fn writeResult(w: *std.Io.Writer, id: std.json.Value, result_json: []const u8) !void {
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try writeId(w, id);
    try w.writeAll(",\"result\":");
    try w.writeAll(result_json);
    try w.writeAll("}\n");
}

/// Writes a JSON-RPC error line with ACP's optional `data` object. Unknown
/// sessions carry `data.sessionId`; every other error carries none.
pub fn writeErrorDataResponse(w: *std.Io.Writer, id: ?std.json.Value, code: i32, message: []const u8, data_json: ?[]const u8) !void {
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    if (id) |value| try writeId(w, value) else try w.writeAll("null");
    try w.print(",\"error\":{{\"code\":{d},\"message\":", .{code});
    try chat.writeJsonString(w, message);
    if (data_json) |data| {
        try w.writeAll(",\"data\":");
        try w.writeAll(data);
    }
    try w.writeAll("}}\n");
}

/// The envelope every notification shares, up to the point its params begin.
fn writeNotificationPrefix(w: *std.Io.Writer, method: []const u8) !void {
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"method\":");
    try chat.writeJsonString(w, method);
    try w.writeAll(",\"params\":");
}

/// Writes an ACP notification line. `session_id` and `update_json` are the
/// `params` fields; `update_json` is a complete JSON object.
fn writeNotification(w: *std.Io.Writer, method: []const u8, params_json: []const u8) !void {
    try writeNotificationPrefix(w, method);
    try w.writeAll(params_json);
    try w.writeAll("}\n");
}

/// The notification envelope up to the params, with `session/update` already
/// JSON-encoded: the method every chunk and tool frame names, spelled out so
/// it is not re-escaped by `writeNotificationPrefix` once per frame. The
/// bytes are the ones that prefix writes for that method: nothing in
/// `session/update` needs an escape, so its encoding is itself quoted.
fn writeSessionUpdatePrefix(w: *std.Io.Writer) !void {
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":");
}

/// Writes one whole `session/update` frame for a message chunk: envelope,
/// params and newline.
///
/// This is the frame the streaming path writes once per content chunk, which
/// is why it is a writer rather than a builder that returns an owned slice: the
/// caller keeps one buffer for the prompt and every chunk lands in it, so a
/// prompt that streams thousands of chunks allocates the frame once instead of
/// once per chunk.
pub fn writeMessageUpdateNotification(w: *std.Io.Writer, session_id: []const u8, kind: MessageKind, text: []const u8) !void {
    try writeSessionUpdatePrefix(w);
    try writeMessageUpdate(w, session_id, kind, text);
    try w.writeAll("}\n");
}

/// Writes one whole `session/update` frame for a tool call or update. Same
/// contract as `writeMessageUpdateNotification`, for the frames a tool call
/// emits: `pending`, `in_progress` and its terminal status.
pub fn writeToolUpdateNotification(
    w: *std.Io.Writer,
    allocator: std.mem.Allocator,
    session_id: []const u8,
    id: []const u8,
    name: []const u8,
    args_json: []const u8,
    status: ToolStatus,
    output: []const u8,
) !void {
    try writeSessionUpdatePrefix(w);
    try writeToolUpdate(w, allocator, session_id, id, name, args_json, status, output);
    try w.writeAll("}\n");
}

fn writeId(w: *std.Io.Writer, id: std.json.Value) !void {
    switch (id) {
        .string => |s| try chat.writeJsonString(w, s),
        .integer => |n| try w.print("{d}", .{n}),
        // The exact digits a `.number_string` id was sent with, past `i64`:
        // printing them back keeps a reply matched to its request instead
        // of rounding through a float or answering null.
        .number_string => |s| try w.writeAll(s),
        // A finite float id prints as its decimal value (`1.5`, `100` for
        // `1e2`), which a client reads back as the same number. A
        // non-finite one -- only a hand-built value, never a parsed frame --
        // has no JSON spelling, so it takes the null fallback below.
        .float => |f| if (std.math.isFinite(f)) try w.print("{d}", .{f}) else try w.writeAll("null"),
        .null => try w.writeAll("null"),
        // The parser admits no other shape, but a caller building an id by
        // hand gets the same fallback rather than invalid JSON.
        else => try w.writeAll("null"),
    }
}

/// Builds the `session/update` params for a message chunk. Only the
/// frame-equality test builds params this way; production writes the whole
/// frame through `writeMessageUpdateNotification`.
fn messageUpdateJson(allocator: std.mem.Allocator, session_id: []const u8, kind: MessageKind, text: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    try writeMessageUpdate(&aw.writer, session_id, kind, text);
    return aw.toOwnedSlice();
}

/// A JSON string whose bytes need no escape, quoted directly. Only for
/// spellings this file fixes at compile time -- an enum tag here or a
/// `toolKind` arm -- which carry no quote, backslash or control byte, so
/// the bytes are the ones `chat.writeJsonString` writes for them without
/// scanning the string to prove it. The streaming path writes one such
/// tag per chunk, and the frame-equality test below pins the bytes.
fn writeQuotedLiteral(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    try w.writeAll(s);
    try w.writeByte('"');
}

/// The `session/update` params for a message chunk, into the caller's writer.
/// This is the frame the streaming path writes once per content chunk, so the
/// constant text either side of the kind tag is written with the quote that
/// opens and closes it in the same `writeAll` rather than through
/// `writeQuotedLiteral`: the bytes are the same concatenation, with two fewer
/// writer calls on that path.
fn writeMessageUpdate(w: *std.Io.Writer, session_id: []const u8, kind: MessageKind, text: []const u8) !void {
    try w.writeAll("{\"sessionId\":");
    try chat.writeJsonString(w, session_id);
    try w.writeAll(",\"update\":{\"sessionUpdate\":\"");
    try w.writeAll(@tagName(kind));
    try w.writeAll("\",\"content\":{\"type\":\"text\",\"text\":");
    try chat.writeJsonString(w, text);
    try w.writeAll("}}}");
}

/// Builds the `session/update` params for a tool call or update.
///
/// `args_json` travels only on the `pending` frame, which is the `tool_call`
/// one: ACP's client merges every later `tool_call_update` into the call it
/// already holds by `toolCallId`, so the arguments are on record from the
/// first frame and repeating them is bytes on the wire and a second parse of
/// the same bytes for a client that already has them. The arguments of one
/// call are what the model streamed, which for a `write` is the file it is
/// writing, and every status would otherwise carry a copy of it and validate
/// it again: a call is emitted three times, `pending`, `in_progress` and its
/// terminal status. The parse behind `std.json.validate` is a walk of the
/// whole value, so it is done once per call rather than once per frame.
pub fn toolUpdateJson(
    allocator: std.mem.Allocator,
    session_id: []const u8,
    id: []const u8,
    name: []const u8,
    args_json: []const u8,
    status: ToolStatus,
    output: []const u8,
) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    try writeToolUpdate(&aw.writer, allocator, session_id, id, name, args_json, status, output);
    return aw.toOwnedSlice();
}

/// The `session/update` params for a tool call or update, into the caller's
/// writer. `allocator` is only the one `std.json.validate` walks with.
fn writeToolUpdate(
    w: *std.Io.Writer,
    allocator: std.mem.Allocator,
    session_id: []const u8,
    id: []const u8,
    name: []const u8,
    args_json: []const u8,
    status: ToolStatus,
    output: []const u8,
) !void {
    try w.writeAll("{\"sessionId\":");
    try chat.writeJsonString(w, session_id);
    const initial = status == .pending;
    try w.writeAll(",\"update\":{\"sessionUpdate\":");
    try w.writeAll(if (initial) "\"tool_call\"" else "\"tool_call_update\"");
    try w.writeAll(",\"toolCallId\":");
    try chat.writeJsonString(w, id);
    if (initial) {
        try w.writeAll(",\"title\":");
        try chat.writeJsonString(w, name);
        try w.writeAll(",\"name\":");
        try chat.writeJsonString(w, name);
        try w.writeAll(",\"kind\":");
        try writeQuotedLiteral(w, toolKind(name));
        // The one frame the arguments travel on, and the one place they are
        // validated: a `rawInput` that is not JSON is left out rather than
        // written into the notification, and a later status has nothing to
        // validate against.
        if (args_json.len != 0 and (std.json.validate(allocator, args_json) catch false)) {
            try w.writeAll(",\"rawInput\":");
            try w.writeAll(args_json);
        }
    }
    try w.writeAll(",\"status\":");
    try writeQuotedLiteral(w, @tagName(status));
    if (output.len != 0) {
        try w.writeAll(",\"content\":[{\"type\":\"content\",\"content\":{\"type\":\"text\",\"text\":");
        try chat.writeJsonString(w, output);
        try w.writeAll("}}]");
    }
    try w.writeAll("}}");
}

/// The ACP `kind` a tool call is announced under. Resolved through
/// `chat.Tool`, so a variant added to the enum without an arm here stops the
/// build rather than falling through to `other` silently; a name no tool
/// has -- an MCP tool, a skill -- is `other`, which is the unknown-kind
/// spelling the protocol gives a caller that cannot classify a call.
fn toolKind(name: []const u8) []const u8 {
    const tool = chat.Tool.fromName(name) orelse return "other";
    return switch (tool) {
        .bash => "execute",
        .read, .read_many, .stat => "read",
        .write, .edit, .multi_edit, .apply_patch, .json_edit, .file_ops => "edit",
        .search, .ast, .git, .outline, .glob, .tree, .diff, .find_symbol => "search",
        .todo, .memory, .think => "other",
    };
}

/// Builds the `initialize` result. Protocol version negotiation is the
/// client's version when this agent supports it, and this agent only supports
/// version 1, so the answer is 1 either way. `loadSession` stays false: a
/// session lives in memory for the connection, so `session/load` replays one
/// this connection still holds rather than restoring one from another.
pub fn initializeResultJson(allocator: std.mem.Allocator, version: []const u8) ![]u8 {
    return allocator.print(
        \\{{"protocolVersion":{d},"agentCapabilities":{{"loadSession":false,"_meta":{{"microagent.dev/systemPrompt":true}},"promptCapabilities":{s},"mcpCapabilities":{{"http":true,"sse":false}},"sessionCapabilities":{s}}},"agentInfo":{{"name":"{s}","title":"microagent","version":"{s}"}},"authMethods":[]}}
    , .{ protocol_version, prompt_capabilities_json, session_capabilities_json, agent_name, version });
}

test "JSON-RPC requests preserve IDs and reject invalid envelopes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const request = try parseRequest(a, "{\"jsonrpc\":\"2.0\",\"id\":\"abc\",\"method\":\"initialize\",\"params\":{}}");
    try std.testing.expectEqualStrings("abc", request.id.?.string);
    try std.testing.expectEqualStrings("initialize", request.method);
    const notification = try parseRequest(a, "{\"jsonrpc\":\"2.0\",\"method\":\"session/cancel\"}");
    try std.testing.expect(notification.id == null);
    try std.testing.expect(notification.isNotification());
    try std.testing.expect(!request.isNotification());
    // An explicit JSON null id is a request that expects a response, not a
    // notification: collapsing the two would answer it with no frame at all.
    const null_id = try parseRequest(a, "{\"jsonrpc\":\"2.0\",\"id\":null,\"method\":\"initialize\",\"params\":{}}");
    try std.testing.expect(null_id.id != null);
    try std.testing.expect(!null_id.isNotification());
    // A number id in any spelling JSON allows: a float one is a request
    // expecting a reply matched to its number, and an integer past `i64`
    // a `number_string` whose digits the reply must carry back exactly.
    const float_id = try parseRequest(a, "{\"jsonrpc\":\"2.0\",\"id\":1.5,\"method\":\"initialize\",\"params\":{}}");
    try std.testing.expect(!float_id.isNotification());
    const big_id = try parseRequest(a, "{\"jsonrpc\":\"2.0\",\"id\":18446744073709551615,\"method\":\"initialize\",\"params\":{}}");
    try std.testing.expect(!big_id.isNotification());
    {
        var aw: std.Io.Writer.Allocating = .init(a);
        try writeResult(&aw.writer, float_id.id.?, "{}");
        try std.testing.expect(std.mem.indexOf(u8, aw.written(), "\"id\":1.5") != null);
        var bw: std.Io.Writer.Allocating = .init(a);
        try writeResult(&bw.writer, big_id.id.?, "{}");
        try std.testing.expect(std.mem.indexOf(u8, bw.written(), "\"id\":18446744073709551615") != null);
    }
    // A float id the binary parse underflows (`1e-400` reads as 0.0) or
    // signs (`-0.0` prints as `-0`) must still answer with the number the
    // client sent, not the rounded neighbour: the reply id has to match
    // the request id exactly or the client never pairs them.
    for ([_][]const u8{ "1e-400", "-0.0", "-1e-400", "1.50" }) |spelling| {
        const frame = try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"method\":\"initialize\",\"params\":{{}}}}", .{spelling});
        const parsed = try parseRequest(a, frame);
        var aw: std.Io.Writer.Allocating = .init(a);
        try writeResult(&aw.writer, parsed.id.?, "{}");
        const wanted = try std.fmt.allocPrint(a, "\"id\":{s}", .{spelling});
        try std.testing.expect(std.mem.indexOf(u8, aw.written(), wanted) != null);
    }
    // The same float id spelled after long string members and a nested
    // object: `rawFloatId` walks past those values to reach it, and a walk
    // that miscounts an escape there names no id (or the wrong bytes), so
    // the reply would carry the parsed float instead of the digits sent.
    for ([_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"method\":\"initialize\",\"params\":{\"note\":\"a\\\"b\\\\c long text here\"},\"id\":1.50}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"initialize\",\"params\":[\"x\\\"y\",{\"deep\":\"p\\\\q\"}],\"id\":-0.0}",
    }) |late_frame| {
        const parsed = try parseRequest(a, late_frame);
        var aw: std.Io.Writer.Allocating = .init(a);
        try writeResult(&aw.writer, parsed.id.?, "{}");
        const wanted = if (std.mem.indexOf(u8, late_frame, "1.50")) |_| "\"id\":1.50" else "\"id\":-0.0";
        try std.testing.expect(std.mem.indexOf(u8, aw.written(), wanted) != null);
    }
    try std.testing.expectError(error.InvalidRequest, parseRequest(a, "{\"jsonrpc\":\"1.0\",\"method\":\"x\"}"));
    try std.testing.expectError(error.InvalidRequest, parseRequest(a, "{\"jsonrpc\":\"2.0\",\"id\":true,\"method\":\"x\"}"));
    try std.testing.expectError(error.InvalidRequest, parseRequest(a, "{\"jsonrpc\":\"2.0\",\"method\":\"x\",\"params\":false}"));
    // A duplicated top-level `id` is refused, never answered with one of
    // the two ids: the byte walk `rawFloatId` names the first id spelling
    // while the parsed value would name another, so answering either
    // could carry an id the request being answered never sent. The parse
    // refuses the duplicate (`DuplicateField`, answered as a parse error
    // by the caller); pin it so a parser change to last-wins cannot
    // silently turn the reply id into whichever spelling came first.
    try std.testing.expectError(error.DuplicateField, parseRequest(a, "{\"jsonrpc\":\"2.0\",\"id\":1e-400,\"id\":2.5,\"method\":\"initialize\",\"params\":{}}"));
    try std.testing.expectError(error.DuplicateField, parseRequest(a, "{\"jsonrpc\":\"2.0\",\"id\":\"a\",\"id\":\"b\",\"method\":\"initialize\",\"params\":{}}"));
}

// A client frame is the one input on this connection that arrives from a
// process this run did not start, and `parseRequest` is the first thing that
// reads it. The corpus covers the envelopes a client actually sends and the
// ones a truncated or wrong one spells: a request, a notification, a null id,
// an array of params, a version that is not 2.0, a method carrying a NUL, an
// id or a params member of a type the envelope does not allow, a frame that is
// not an object, and one that stops mid-token. `std.testing.fuzz` runs this
// corpus on every `zig build test`, and through the fuzzer's mutations when
// the test binary is built in fuzz mode.
const request_corpus = [_][]const u8{
    "",
    "{",
    "[]",
    "null",
    "\"initialize\"",
    "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}",
    "{\"jsonrpc\":\"2.0\",\"id\":\"abc\",\"method\":\"session/prompt\",\"params\":{\"sessionId\":\"s\",\"prompt\":[]}}",
    "{\"jsonrpc\":\"2.0\",\"method\":\"session/cancel\",\"params\":{\"sessionId\":\"s\"}}",
    "{\"jsonrpc\":\"2.0\",\"id\":null,\"method\":\"session/new\",\"params\":null}",
    "{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"x\",\"params\":[]}",
    "{\"jsonrpc\":\"1.0\",\"id\":1,\"method\":\"x\"}",
    "{\"jsonrpc\":\"2.0\",\"id\":true,\"method\":\"x\"}",
    "{\"jsonrpc\":\"2.0\",\"method\":\"x\",\"params\":false}",
    "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"has\\u0000nul\"}",
    "{\"jsonrpc\":\"2.0\",\"id\":1}",
    "{\"method\":\"x\"}",
    "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"x\",\"params\":{\"a\":[1,{\"b\":[]}]}}",
    "{\"jsonrpc\":\"2.0\",\"id\":-7,\"method\":\"session/set_mode\",\"params\":{\"modeId\":\"code\"}}",
    "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"x\"}{\"jsonrpc\":\"2.0\"}",
    "\u{feff}{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}",
    "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"bad\\ud800method\"}",
};

test "a fuzzed client frame is a request only when its envelope says so" {
    try std.testing.fuzz({}, fuzzRequest, .{ .corpus = &request_corpus });
}

fn fuzzRequest(_: void, smith: *std.testing.Smith) !void {
    var scratch: [4 * 1024]u8 = undefined;
    const frame: []const u8 = if (smith.in) |seed| seed else scratch[0..smith.slice(&scratch)];

    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const parsed = parseRequest(arena, frame) catch |err| switch (err) {
        // Both are a frame this run declines to answer, and a crash is what
        // the fuzzer is here to see: an out-of-memory is the arena failing,
        // which is not a property of the frame.
        error.InvalidRequest, error.SyntaxError, error.UnexpectedEndOfInput, error.FrameTooDeep => return,
        else => return err,
    };

    // A frame the parser accepts is one object whose version, method, id and
    // params are exactly the members it read, so a second reading of the same
    // bytes has to name the same request. The two readings share no scanner:
    // `parseRequest` reads the depth from the bytes and parses once to build
    // the value, and this walks the object the second build returned.
    const again = try std.json.parseFromSliceLeaky(std.json.Value, arena, chat.stripBom(frame), .{});
    const object = switch (again) {
        .object => |o| o,
        else => return error.TestUnexpectedResult,
    };
    const version = object.get("jsonrpc") orelse return error.TestUnexpectedResult;
    try std.testing.expect(version == .string and std.mem.eql(u8, version.string, "2.0"));
    const method = object.get("method") orelse return error.TestUnexpectedResult;
    try std.testing.expect(method == .string and std.mem.indexOfScalar(u8, method.string, 0) == null);
    try std.testing.expectEqualStrings(method.string, parsed.method);
    if (object.get("id")) |id| switch (id) {
        .string, .integer, .float, .number_string, .null => try std.testing.expect(parsed.id != null),
        else => return error.TestUnexpectedResult,
    } else try std.testing.expect(parsed.id == null);
    if (object.get("params")) |params| switch (params) {
        .object, .array, .null => try std.testing.expect(parsed.params != null),
        else => return error.TestUnexpectedResult,
    } else try std.testing.expect(parsed.params == null);

    // The same bytes read twice name the same request: the parser holds no
    // state across calls, and a frame it accepted once is one it accepts again.
    const twice = try parseRequest(arena, frame);
    try std.testing.expectEqualStrings(parsed.method, twice.method);
    try std.testing.expectEqual(parsed.id == null, twice.id == null);
    try std.testing.expectEqual(parsed.params == null, twice.params == null);
}

// `parseRequest` above reads the envelope; a session's params are the next
// thing a client controls, and they decide things with operator authority:
// `cwd` and the additional directories bound where tools may write, the MCP
// servers name a command and its environment (or a remote URL and its
// credential header), and a prompt's blocks are flattened into the text the
// model receives. A fuzzer that only reached the envelope never saw those
// arms -- a header name carrying a colon, an env key carrying `=`, a
// `file:///` resource_link whose shown path differs from its URI. The corpus
// is the shapes a client sends and the truncations of them: stdio and http
// servers, an unknown transport, NULs in the strings the parser refuses,
// relative and empty directories, and text, resource_link, embedded-text,
// blob and image prompt blocks. `std.testing.fuzz` runs this corpus on every
// `zig build test`, and through the fuzzer's mutations when the test binary
// is built in fuzz mode.
const params_corpus = [_][]const u8{
    "",
    "{",
    "[]",
    "null",
    "{}",
    "{\"cwd\":\"/tmp\",\"mcpServers\":[]}",
    "{\"cwd\":\"/tmp\",\"mcpServers\":[{\"name\":\"tools\",\"command\":\"/bin/server\",\"args\":[\"--stdio\"],\"env\":[{\"name\":\"KEY\",\"value\":\"secret\"}]}]}",
    "{\"cwd\":\"/workspace\",\"additionalDirectories\":[\"/tmp/shared\"],\"mcpServers\":[{\"type\":\"http\",\"name\":\"remote\",\"url\":\"https://example.test/mcp\",\"headers\":[{\"name\":\"Authorization\",\"value\":\"Bearer token\"}]}]}",
    "{\"cwd\":\"relative\",\"mcpServers\":[]}",
    "{\"cwd\":\"\",\"mcpServers\":[]}",
    "{\"cwd\":\"/tmp\\u0000x\",\"mcpServers\":[]}",
    "{\"cwd\":\"/tmp\"}",
    "{\"cwd\":\"/tmp\",\"mcpServers\":{}}",
    "{\"cwd\":\"/tmp\",\"additionalDirectories\":[\"relative\"],\"mcpServers\":[]}",
    "{\"cwd\":\"/tmp\",\"mcpServers\":[{\"name\":\"\",\"command\":\"/bin/server\",\"args\":[]}]}",
    "{\"cwd\":\"/tmp\",\"mcpServers\":[{\"name\":\"x\",\"command\":\"\",\"args\":[]}]}",
    "{\"cwd\":\"/tmp\",\"mcpServers\":[{\"name\":\"x\",\"command\":\"/bin/server\",\"args\":[7]}]}",
    "{\"cwd\":\"/tmp\",\"mcpServers\":[{\"name\":\"x\",\"command\":\"/bin/server\",\"args\":[],\"env\":[{\"name\":\"A=B\",\"value\":\"v\"}]}]}",
    "{\"cwd\":\"/tmp\",\"mcpServers\":[{\"name\":\"x\",\"command\":\"/bin/server\",\"args\":[],\"env\":[{\"name\":\"K\"}]}]}",
    "{\"cwd\":\"/tmp\",\"mcpServers\":[{\"type\":\"bogus\",\"name\":\"x\",\"url\":\"https://example.test\"}]}",
    "{\"cwd\":\"/tmp\",\"mcpServers\":[{\"type\":\"sse\",\"name\":\"x\",\"url\":\"https://example.test/mcp\"}]}",
    "{\"cwd\":\"/tmp\",\"mcpServers\":[{\"type\":\"http\",\"name\":\"x\",\"url\":\"https://example.test/mcp\",\"headers\":[{\"name\":\"X-Key:\",\"value\":\"v\"}]}]}",
    "{\"cwd\":\"/tmp\",\"mcpServers\":[{\"type\":\"http\",\"name\":\"x\",\"url\":\"https://example.test/mcp\",\"headers\":[{\"name\":\"X Key\",\"value\":\"v\"}]}]}",
    "{\"cwd\":\"/tmp\",\"mcpServers\":[{\"type\":\"http\",\"name\":\"x\",\"url\":\"https://example.test/mcp\",\"headers\":[{\"name\":\"X-Key\",\"value\":\"a\\r\\nb\"}]}]}",
    "{\"cwd\":\"/tmp\",\"mcpServers\":[{\"type\":\"http\",\"name\":\"x\",\"url\":\"https://example.test/mcp\",\"headers\":[{\"name\":\"Authorization\",\"value\":\"Basic abc\"},{\"name\":\"X-Api-Key\",\"value\":\"k\"}]}]}",
    "{\"cwd\":\"/tmp\",\"mcpServers\":[{\"type\":\"http\",\"name\":\"x\",\"url\":\"https://example.test/mcp\",\"headers\":[{\"name\":\"Accept\",\"value\":\"text/event-stream\"},{\"name\":\"X-Api-Key\",\"value\":\"k\"}]}]}",
    "{\"sessionId\":\"s\",\"prompt\":[]}",
    "{\"sessionId\":\"s\",\"prompt\":[{\"type\":\"text\",\"text\":\"hello\"}]}",
    "{\"sessionId\":\"s\",\"prompt\":[{\"type\":\"text\",\"text\":\"a\"},{\"type\":\"resource_link\",\"uri\":\"file:///tmp/a\",\"name\":\"a\"},{\"type\":\"resource\",\"resource\":{\"uri\":\"file:///tmp/b\",\"text\":\"body\"}}]}",
    "{\"sessionId\":\"s\",\"prompt\":[{\"type\":\"resource_link\",\"uri\":\"https://example.test/x\"}]}",
    "{\"sessionId\":\"s\",\"prompt\":[{\"type\":\"resource\",\"resource\":{\"uri\":\"file:///tmp/b\",\"blob\":\"AA==\"}}]}",
    "{\"sessionId\":\"s\",\"prompt\":[{\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":\"AA==\"}]}",
    "{\"sessionId\":\"s\",\"prompt\":[{\"type\":\"text\"}]}",
    "{\"sessionId\":\"s\",\"prompt\":[{\"type\":\"resource\",\"resource\":{\"uri\":\"file:///tmp/b\"}}]}",
    "{\"prompt\":[{\"type\":\"text\",\"text\":\"no session\"}]}",
    "{\"sessionId\":\"s\\u0000\",\"prompt\":[]}",
    "{\"cwd\":\"/tmp\",\"mcpServers\":[{\"name\":\"x\",\"command\":\"/bin/server\",\"args\":[],\"env\":[{\"name\":\"K\",\"value\":\"v\\u0000\"}]}]}",
};

test "a fuzzed session params value is a session or a prompt, or is refused" {
    try std.testing.fuzz({}, fuzzParams, .{ .corpus = &params_corpus });
}

/// One seed is read both ways a client addresses it -- as the params of
/// `session/new` and of `session/prompt` -- so mutations of either corpus
/// shape reach both parsers. The assertions are the refusals the callers
/// rely on: an accepted session's directories are absolute and carry no
/// NUL, its servers are the ones the params named with env keys and header
/// names that cannot split a line, and an accepted prompt's flattened text
/// is the text and resource bodies the blocks carried -- never the base64
/// of a blob, and never a block kind this agent refuses carried through.
fn fuzzParams(_: void, smith: *std.testing.Smith) !void {
    var scratch: [4 * 1024]u8 = undefined;
    const frame: []const u8 = if (smith.in) |seed| seed else scratch[0..smith.slice(&scratch)];

    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, frame, .{}) catch |err| switch (err) {
        error.SyntaxError, error.UnexpectedEndOfInput => return,
        else => return err,
    };
    if (value != .object) {
        try std.testing.expectError(error.InvalidParams, parseNewSession(arena, value));
        try std.testing.expectError(error.InvalidParams, parsePrompt(arena, value));
        return;
    }

    if (parseNewSession(arena, value)) |session| {
        try std.testing.expect(absolutePath(session.cwd));
        try std.testing.expectEqual(session.mcp_servers.len, session.servers.len);
        // The servers are the params' own entries, in order: the same list
        // under both views, or a caller that rejects a transport sees a
        // different server than the one it would connect. An omitted or null
        // `mcpServers` is the empty list the parser promises, so it offers
        // nothing to compare against.
        const offered: []const std.json.Value = blk: {
            const list = value.object.get("mcpServers") orelse break :blk &.{};
            if (list == .null) break :blk &.{};
            break :blk list.array.items;
        };
        try std.testing.expectEqual(offered.len, session.servers.len);
        for (session.servers, session.mcp_servers, offered) |entry, full, item| {
            try std.testing.expectEqualStrings(entry.name, full.entry.name);
            try std.testing.expect(entry.name.len != 0);
            try std.testing.expect(std.mem.indexOfScalar(u8, entry.name, 0) == null);
            switch (full.transport) {
                .stdio => {
                    try std.testing.expect(entry.command.len != 0);
                    try std.testing.expectEqualStrings(entry.command, try stringField(item, "command"));
                    const args = item.object.get("args").?.array.items;
                    try std.testing.expectEqual(args.len, entry.args.len);
                    for (args, entry.args) |arg, got| try std.testing.expectEqualStrings(arg.string, got);
                    const env = if (item.object.get("env")) |e| e.array.items else &[_]std.json.Value{};
                    try std.testing.expectEqual(env.len, entry.env.len);
                    for (env, entry.env) |pair, got| {
                        try std.testing.expectEqualStrings(try stringField(pair, "name"), got[0]);
                        try std.testing.expectEqualStrings(try stringField(pair, "value"), got[1]);
                        try std.testing.expect(mcp.validEnvName(got[0]));
                        try std.testing.expect(std.mem.indexOfScalar(u8, got[1], 0) == null);
                    }
                },
                .http, .sse => {
                    try std.testing.expect(entry.url.len != 0);
                    try std.testing.expectEqualStrings(entry.url, try stringField(item, "url"));
                    try std.testing.expect(entry.api_key_header.len != 0);
                    const headers = if (item.object.get("headers")) |h| h.array.items else &[_]std.json.Value{};
                    try std.testing.expectEqual(headers.len, entry.headers.len);
                    for (headers, entry.headers) |pair, got| {
                        try std.testing.expectEqualStrings(try stringField(pair, "name"), got[0]);
                        try std.testing.expectEqualStrings(try stringField(pair, "value"), got[1]);
                        try std.testing.expect(mcp.validHeaderName(got[0]));
                        for (got[1]) |c| try std.testing.expect((c >= 0x20 or c == '\t') and c != 0x7f);
                    }
                    // The credential the transport sends is either the one
                    // the params named as a Bearer token, a header the
                    // params carried verbatim, or no key at all: never a
                    // value no header spelled, and never the token of a
                    // non-Bearer Authorization scheme re-sent as a Bearer.
                    if (entry.api_key.len != 0) {
                        var named_key = false;
                        for (entry.headers) |header| {
                            if (std.mem.eql(u8, header[0], entry.api_key_header) and
                                std.mem.eql(u8, header[1], entry.api_key)) named_key = true;
                            if (std.mem.eql(u8, header[0], entry.api_key_header) and
                                std.ascii.startsWithIgnoreCase(header[1], "Bearer ") and
                                std.mem.eql(u8, header[1]["Bearer ".len..], entry.api_key)) named_key = true;
                        }
                        try std.testing.expect(named_key);
                    }
                },
            }
        }
        for (session.additional_directories) |dir| try std.testing.expect(absolutePath(dir));
    } else |err| {
        try std.testing.expectEqual(error.InvalidParams, err);
    }

    if (parsePrompt(arena, value)) |prompt| {
        try std.testing.expectEqualStrings(value.object.get("sessionId").?.string, try stringField(value, "sessionId"));
        const blocks = value.object.get("prompt").?.array.items;
        for (blocks) |block| {
            const kind = try stringField(block, "type");
            if (std.mem.eql(u8, kind, "text")) {
                try std.testing.expect(std.mem.indexOf(u8, prompt.text, try stringField(block, "text")) != null);
            } else if (std.mem.eql(u8, kind, "resource_link")) {
                const uri = try stringField(block, "uri");
                try std.testing.expect(std.mem.indexOf(u8, prompt.text, uri) != null);
                const name = (try optionalStringField(block, "name")) orelse uri;
                try std.testing.expect(std.mem.indexOf(u8, prompt.text, name) != null);
            } else if (std.mem.eql(u8, kind, "resource")) {
                const resource = block.object.get("resource").?;
                const uri = try stringField(resource, "uri");
                try std.testing.expect(std.mem.indexOf(u8, prompt.text, uri) != null);
                if (resource.object.get("text")) |text_value| {
                    try std.testing.expect(std.mem.indexOf(u8, prompt.text, text_value.string) != null);
                } else {
                    try std.testing.expect(std.mem.indexOf(u8, prompt.text, resource.object.get("blob").?.string) == null);
                }
            } else {
                return error.TestUnexpectedResult;
            }
        }
    } else |err| {
        try std.testing.expectEqual(error.InvalidParams, err);
    }
}

test "ACP session accepts stdio MCP servers and rejects invalid input" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"cwd":"/tmp","mcpServers":[{"name":"tools","command":"/bin/server","args":["--stdio"],"env":[{"name":"KEY","value":"secret"}]}]}
    , .{});
    const session = try parseNewSession(a, good);
    try std.testing.expectEqualStrings("/tmp", session.cwd);
    try std.testing.expectEqualStrings("--stdio", session.servers[0].args[0]);
    try std.testing.expectEqualStrings("secret", session.servers[0].env[0][1]);
    const bad = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"cwd":"relative","mcpServers":[]}
    , .{});
    try std.testing.expectError(error.InvalidParams, parseNewSession(a, bad));
    // An omitted `mcpServers` is the empty list, as the doc above promises;
    // an explicit null is invalid params (the field's type is an array). Any other non-array type is also invalid params.
    const omitted = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"cwd":"/tmp"}
    , .{});
    const bare = try parseNewSession(a, omitted);
    try std.testing.expectEqual(@as(usize, 0), bare.servers.len);
    const nulled = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"cwd":"/tmp","mcpServers":null}
    , .{});
    try std.testing.expectError(error.InvalidParams, parseNewSession(a, nulled));
    const wrong_type = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"cwd":"/tmp","mcpServers":"none"}
    , .{});
    try std.testing.expectError(error.InvalidParams, parseNewSession(a, wrong_type));
}

test "ACP session accepts http MCP servers and optional directories" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const value = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"cwd":"/workspace","additionalDirectories":["/tmp/shared"],"mcpServers":[{"type":"http","name":"remote","url":"https://example.test/mcp","headers":[{"name":"Authorization","value":"Bearer token"}]}]}
    , .{});
    const session = try parseNewSession(a, value);
    try std.testing.expectEqual(@as(usize, 1), session.additional_directories.len);
    try std.testing.expectEqualStrings("/tmp/shared", session.additional_directories[0]);
    try std.testing.expectEqualStrings("https://example.test/mcp", session.servers[0].url);
    try std.testing.expectEqualStrings("token", session.servers[0].api_key);
    try std.testing.expectEqualStrings("Authorization", session.servers[0].api_key_header);
    try std.testing.expectEqual(session.mcp_servers[0].transport, .http);
    // A remote url this run will not POST to is refused here, where the
    // caller can act on it, rather than accepted into the session and then
    // skipped by `openRemote`.
    const plain_http = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"cwd":"/workspace","mcpServers":[{"type":"http","name":"remote","url":"http://mcp.example.com/mcp"}]}
    , .{});
    try std.testing.expectError(error.InvalidParams, parseNewSession(a, plain_http));
    const userinfo = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"cwd":"/workspace","mcpServers":[{"type":"http","name":"remote","url":"https://user:pw@mcp.example.com/mcp"}]}
    , .{});
    try std.testing.expectError(error.InvalidParams, parseNewSession(a, userinfo));
    // The name, env and header rules are the config path's, held at this
    // boundary where the caller can act on the refusal: a server name
    // carrying the exposed-name separator, an env name a child cannot read
    // as one variable, a header name that is not a token, and a header value
    // holding a control byte other than tab are each refused rather than
    // carried into the session.
    for ([_][]const u8{
        "{\"cwd\":\"/tmp\",\"mcpServers\":[{\"name\":\"a__b\",\"command\":\"/bin/server\",\"args\":[]}]}",
        "{\"cwd\":\"/tmp\",\"mcpServers\":[{\"name\":\"a/b\",\"command\":\"/bin/server\",\"args\":[]}]}",
        "{\"cwd\":\"/tmp\",\"mcpServers\":[{\"name\":\"x\",\"command\":\"/bin/server\",\"args\":[],\"env\":[{\"name\":\"A B\",\"value\":\"v\"}]}]}",
        "{\"cwd\":\"/tmp\",\"mcpServers\":[{\"name\":\"x\",\"command\":\"/bin/server\",\"args\":[],\"env\":[{\"name\":\"$A\",\"value\":\"v\"}]}]}",
        "{\"cwd\":\"/tmp\",\"mcpServers\":[{\"type\":\"http\",\"name\":\"x\",\"url\":\"https://example.test/mcp\",\"headers\":[{\"name\":\"X Key\",\"value\":\"v\"}]}]}",
        "{\"cwd\":\"/tmp\",\"mcpServers\":[{\"type\":\"http\",\"name\":\"x\",\"url\":\"https://example.test/mcp\",\"headers\":[{\"name\":\"X-Key\",\"value\":\"a\\u0001b\"}]}]}",
    }) |refused| {
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, refused, .{});
        try std.testing.expectError(error.InvalidParams, parseNewSession(a, parsed));
    }
    // A tab inside a header value is the one control byte the config path
    // allows, and it is allowed here too.
    const tabbed = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"cwd":"/tmp","mcpServers":[{"type":"http","name":"x","url":"https://example.test/mcp","headers":[{"name":"X-Key","value":"a\tb"}]}]}
    , .{});
    try std.testing.expectEqual(@as(usize, 1), (try parseNewSession(a, tabbed)).servers.len);
    const loopback = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"cwd":"/workspace","mcpServers":[{"type":"http","name":"remote","url":"http://127.0.0.1:8080/mcp"}]}
    , .{});
    try std.testing.expectEqualStrings("http://127.0.0.1:8080/mcp", (try parseNewSession(a, loopback)).servers[0].url);
}

/// The fuzz seeds below split their bytes into fields with `mcp.splitOnNul`,
/// which owns the rule and is shared with the harnesses that call a server, so
/// a seed is split into fields one way rather than two.

// `session/new` is the one request on this connection that decides what this
// run starts and where it may work: the client's bytes become a cwd, a set of
// extra roots, and the command line, arguments, environment and URLs of the MCP
// servers the run spawns or calls. The cases above say what the ordinary
// spellings do; the corpus here is those spellings plus the ones a wrong or
// hostile client sends, and the mutations are the fields nobody wrote down. The
// parts are one line each, nul separated: cwd, server name, command, argument,
// environment name, environment value, url, header name, header value,
// directory.
const session_corpus = [_][]const u8{
    "/workspace\x00tools\x00/bin/server\x00--stdio\x00KEY\x00secret\x00https://example.test/mcp\x00Authorization\x00Bearer t\x00/tmp/shared",
    "/workspace\x00tools\x00/bin/server\x00--stdio\x00\x00\x00\x00\x00\x00",
    "/\x00\x00\x00\x00\x00\x00\x00\x00\x00",
    "relative\x00tools\x00\x00\x00\x00\x00\x00\x00\x00",
    "..\\..\\windows\x00slow\x00cmd.exe\x00/a\x00A=B\x00\x00http://127.0.0.1:9/mcp\x00X-Key:\x00a\r\nHost: x\x00../etc",
    "/tmp/\x1b[31m\x00\x1b[31m\x00/bin/sh\x00-c\x00\u{65e5}\x00\u{8a00}\x00https://\u{202e}mcp\x00\x00\x00/tmp/\u{feff}",
};

test "a fuzzed session request names the servers it asked for, in its own order" {
    try std.testing.fuzz({}, fuzzSessionParams, .{ .corpus = &session_corpus });
}

fn fuzzSessionParams(_: void, smith: *std.testing.Smith) !void {
    var raw: [4 * 1024]u8 = undefined;
    const bytes: []const u8 = if (smith.in) |seed| seed else raw[0..smith.slice(&raw)];
    const parts = mcp.splitOnNul(bytes, 10);

    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    // Half the runs put the client's directory bytes under a root, so the
    // accept path is reached with the fuzzer's bytes in it; the other half
    // sends them as they are, which is the refusal a relative path gets.
    const cwd: []const u8 = if (smith.index(2) == 0) try arena.print("/{s}", .{parts[0]}) else parts[0];

    // A cwd with a nul in it is the one thing no absolute path can be: the
    // spawn would cut the path at that byte. Half the runs send one, so the
    // refusal every string field makes is reached with bytes rather than with
    // a hand-written frame, and the rest reach the assertions below.
    const nul = smith.index(2) == 0;
    const cwd_field: []const u8 = if (nul) try arena.print("{s}\x00tail", .{cwd}) else cwd;

    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.writeAll("{\"cwd\":");
    try chat.writeJsonString(w, cwd_field);

    const dir_count = smith.index(3);
    var dirs: [2][]const u8 = undefined;
    try w.writeAll(",\"additionalDirectories\":[");
    for (0..dir_count) |at| {
        dirs[at] = if (smith.index(2) == 0) try arena.print("/{s}", .{parts[9]}) else parts[9];
        if (at != 0) try w.writeAll(",");
        try chat.writeJsonString(w, dirs[at]);
    }
    try w.writeAll("],\"mcpServers\":[");
    const count = smith.index(3);
    var names: [2][]const u8 = undefined;
    var kinds: [2]Transport = undefined;
    for (0..count) |at| {
        if (at != 0) try w.writeAll(",");
        // A numbered name, so a result that reorders or drops servers is one
        // this check can name rather than a set it happens to match.
        names[at] = try arena.print("{s}{d}", .{ parts[1], at });
        const kind: Transport = switch (smith.index(3)) {
            0 => .stdio,
            1 => .http,
            else => .sse,
        };
        kinds[at] = kind;
        try w.writeAll("{\"name\":");
        try chat.writeJsonString(w, names[at]);
        switch (kind) {
            .stdio => {
                try w.writeAll(",\"command\":");
                try chat.writeJsonString(w, parts[2]);
                const arg_count = smith.index(3);
                try w.writeAll(",\"args\":[");
                for (0..arg_count) |arg_at| {
                    if (arg_at != 0) try w.writeAll(",");
                    try chat.writeJsonString(w, parts[3]);
                }
                try w.writeAll("],\"env\":[");
                if (smith.index(2) == 0) {
                    try w.writeAll("{\"name\":");
                    try chat.writeJsonString(w, parts[4]);
                    try w.writeAll(",\"value\":");
                    try chat.writeJsonString(w, parts[5]);
                    try w.writeAll("}");
                }
                try w.writeAll("]");
            },
            .http, .sse => {
                try w.writeAll(",\"type\":");
                try chat.writeJsonString(w, @tagName(kind));
                try w.writeAll(",\"url\":");
                try chat.writeJsonString(w, parts[6]);
                const header_count = smith.index(3);
                try w.writeAll(",\"headers\":[");
                for (0..header_count) |header_at| {
                    if (header_at != 0) try w.writeAll(",");
                    try w.writeAll("{\"name\":");
                    try chat.writeJsonString(w, parts[7]);
                    try w.writeAll(",\"value\":");
                    try chat.writeJsonString(w, parts[8]);
                    try w.writeAll("}");
                }
                try w.writeAll("]");
            },
        }
        try w.writeAll("}");
    }
    try w.writeAll("]}");

    // The harness wrote the document, so a parse failure here is the harness
    // rather than the client's bytes.
    const params = std.json.parseFromSliceLeaky(std.json.Value, arena, aw.written(), .{}) catch
        return error.TestUnexpectedResult;

    const session = parseNewSession(arena, params) catch |err| switch (err) {
        // The fields this request cannot use: a cwd or directory that is not
        // absolute, a server with no name, no command or no url, an
        // environment name holding the `=` of its own spelling, a header name
        // holding the colon of its line or a line break in either half.
        error.InvalidParams => return,
        else => return err,
    };

    // A cwd this file accepted is one a child can be started in: absolute, and
    // the client's bytes rather than a path the parser invented.
    try std.testing.expect(std.fs.path.isAbsolute(session.cwd));
    try std.testing.expectEqualStrings(cwd, session.cwd);
    try std.testing.expectEqual(dir_count, session.additional_directories.len);
    for (session.additional_directories, 0..) |dir, at| {
        try std.testing.expect(std.fs.path.isAbsolute(dir));
        try std.testing.expectEqualStrings(dirs[at], dir);
    }

    // One entry per server the client sent, in the order it sent them: a
    // server dropped here is a tool set the model was told it has and does
    // not, and one reordered is a session whose listing does not match its
    // request.
    try std.testing.expectEqual(count, session.servers.len);
    try std.testing.expectEqual(count, session.mcp_servers.len);
    for (session.servers, 0..) |entry, at| {
        try std.testing.expectEqualStrings(names[at], entry.name);
        try std.testing.expectEqualStrings(names[at], session.mcp_servers[at].entry.name);
        try std.testing.expectEqual(kinds[at], session.mcp_servers[at].transport);
        // Every pair a spawn is handed is one that can be handed over: a name
        // or value carrying a NUL cuts the command line at that byte.
        for (entry.env) |pair| {
            try std.testing.expect(std.mem.indexOfScalar(u8, pair[0], 0) == null);
            try std.testing.expect(std.mem.indexOfScalar(u8, pair[1], 0) == null);
            try std.testing.expect(std.mem.indexOfScalar(u8, pair[0], '=') == null);
        }
        for (entry.headers) |pair| {
            try std.testing.expect(std.mem.indexOfScalar(u8, pair[0], 0) == null);
            try std.testing.expect(std.mem.indexOfScalar(u8, pair[1], 0) == null);
            try std.testing.expect(std.mem.indexOfAny(u8, pair[0], "\r\n") == null);
            try std.testing.expect(std.mem.indexOfAny(u8, pair[1], "\r\n") == null);
        }
        switch (kinds[at]) {
            .stdio => {
                // A stdio entry is a process this run starts: the command and
                // every argument are the client's bytes, a command that is
                // empty is one the spawn cannot run, and the url of a stdio
                // entry is nothing rather than a leftover.
                try std.testing.expect(entry.command.len != 0);
                try std.testing.expectEqualStrings(parts[2], entry.command);
                try std.testing.expect(std.mem.indexOfScalar(u8, entry.command, 0) == null);
                for (entry.args) |arg| try std.testing.expectEqualStrings(parts[3], arg);
                try std.testing.expectEqualStrings("", entry.url);
            },
            .http, .sse => {
                try std.testing.expect(entry.url.len != 0);
                try std.testing.expectEqualStrings(parts[6], entry.url);
                try std.testing.expectEqualStrings("", entry.command);
                // A bearer token the client sent is carried as the token
                // itself: the MCP client writes the scheme back, so keeping
                // the whole header would put `Bearer Bearer t` on the wire.
                if (entry.headers.len != 0 and std.ascii.eqlIgnoreCase(parts[7], "authorization") and
                    std.ascii.startsWithIgnoreCase(parts[8], "Bearer "))
                {
                    try std.testing.expectEqualStrings(parts[8]["Bearer ".len..], entry.api_key);
                    // The header the token rides in is the one the client
                    // spelled, in its own case, not a default this file chose.
                    try std.testing.expectEqualStrings(parts[7], entry.api_key_header);
                }
            },
        }
    }

    // The same request twice: the parser holds no state, so the session these
    // bytes name is the one they name whatever came before it.
    const again = try parseNewSession(arena, params);
    try std.testing.expectEqualStrings(session.cwd, again.cwd);
    try std.testing.expectEqual(session.servers.len, again.servers.len);
    for (session.servers, again.servers) |entry, repeat| {
        try std.testing.expectEqualStrings(entry.name, repeat.name);
        try std.testing.expectEqualStrings(entry.command, repeat.command);
        try std.testing.expectEqualStrings(entry.url, repeat.url);
    }
}

test "ACP prompts flatten text and resources, and refuse media this agent cannot use" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const value = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"sessionId":"s","prompt":[{"type":"text","text":"hello"},{"type":"resource_link","uri":"file:///tmp/a","name":"a"},{"type":"resource","resource":{"uri":"file:///tmp/b","text":"body"}}]}
    , .{});
    const prompt = try parsePrompt(a, value);
    try std.testing.expect(std.mem.indexOf(u8, prompt.text, "hello") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt.text, "file:///tmp/a") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt.text, "body") != null);
    const image = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"sessionId":"s","prompt":[{"type":"image","mimeType":"image/png","data":"AA=="}]}
    , .{});
    try std.testing.expectError(error.InvalidParams, parsePrompt(a, image));
}

test "an ACP file link reaches the model as the path the filesystem holds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // A space and an accent, spelled the way a URI has to spell them. The
    // model is handed the decoded path, which is the name `read` and `edit`
    // can open, and the URI as it was sent is still named beside it.
    const encoded = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"sessionId":"s","prompt":[{"type":"resource_link","uri":"file:///tmp/caf%C3%A9%20r%C3%A9sum%C3%A9.txt","name":"a"}]}
    , .{});
    const prompt = try parsePrompt(a, encoded);
    try std.testing.expect(std.mem.indexOf(u8, prompt.text, "(/tmp/caf\u{e9} r\u{e9}sum\u{e9}.txt from ") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt.text, "file:///tmp/caf%C3%A9%20r%C3%A9sum%C3%A9.txt") != null);

    // A link with nothing to read back is the path alone, and a URI that is
    // not a local file stays the URI it is: only a `file://` path claims to be
    // a path, and decoding an identifier nobody opens would corrupt it.
    const plain = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"sessionId":"s","prompt":[{"type":"resource_link","uri":"file:///tmp/a","name":"a"}]}
    , .{});
    const plain_prompt = try parsePrompt(a, plain);
    try std.testing.expect(std.mem.indexOf(u8, plain_prompt.text, "(/tmp/a from file:///tmp/a)") != null);
    const remote = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"sessionId":"s","prompt":[{"type":"resource_link","uri":"https://example.test/a%20b","name":"a"}]}
    , .{});
    const remote_prompt = try parsePrompt(a, remote);
    try std.testing.expect(std.mem.indexOf(u8, remote_prompt.text, "https://example.test/a%20b") != null);
    try std.testing.expect(std.mem.indexOf(u8, remote_prompt.text, "a b") == null);
}

// `session/prompt` is the request a client sends once per turn, and its params
// are what this file flattens into the text the model reads: text blocks are
// the turn itself, a `resource_link` is a path the agent's own tools are
// expected to open, and a resource's text is the client's own prose. The corpus
// is one entry per block kind the protocol defines — text, a local file link
// (with an escape, without one, an escape of an escape and one that stops
// mid-token), a remote link, a resource carrying text, one carrying bytes —
// plus the attributes a real client sends: an accent and a space a URI has to
// spell, a name with terminal bytes, a right-to-left override and a byte-order
// mark. The mutations are the attributes nobody wrote down. The parts are one
// line each, nul separated: uri, name, text, session id.
const prompt_corpus = [_][]const u8{
    "\x00\x00hello\x00s",
    "file:///tmp/a.txt\x00a\x00\x00s",
    "file:///tmp/caf%C3%A9%20r%C3%A9sum%C3%A9.txt\x00a\x00\x00s",
    "https://example.test/a%20b\x00a\x00\x00s",
    "file:///tmp/%2541%2\x00\x00\x00s",
    "file:///tmp/\x00\x00\x00s",
    "/tmp/a.txt\x00\x00\x00s",
    "\x1b[31m\x00\x1b[31m\x00\x1b[31m\x00\x1b[31m",
    "\u{65e5}\u{8a00}\x00\u{202e}gnp\x00\u{feff}\x00s",
    "\x00\x00\x00\x00",
};

/// The block kinds a prompt carries. The first five are the ones this agent
/// flattens; the last three are the refusals the protocol's own kinds and a
/// resource with no content spell.
const PromptBlock = enum { text, link, link_file, resource_text, resource_blob, resource_empty, image, audio };

test "a fuzzed prompt is flattened from the blocks the client sent, or refused" {
    try std.testing.fuzz({}, fuzzPromptParams, .{ .corpus = &prompt_corpus });
}

fn fuzzPromptParams(_: void, smith: *std.testing.Smith) !void {
    var raw: [4 * 1024]u8 = undefined;
    const bytes: []const u8 = if (smith.in) |seed| seed else raw[0..smith.slice(&raw)];
    const parts = mcp.splitOnNul(bytes, 4);

    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const count = 1 + smith.index(3);
    // Beside each block, what the harness wrote for it: the kind, the uri the
    // link names, the name the client gave it, and the text it carries. The
    // expectations below are these, not a second reading of the parser under
    // test.
    var kinds: [3]PromptBlock = undefined;
    var uris: [3][]const u8 = undefined;
    var names: [3][]const u8 = undefined;
    var texts: [3][]const u8 = undefined;
    var refused = false;
    // A session id with a nul in it is one this file refuses, because every
    // string it reads is checked for the byte that would cut it in two. Half
    // the runs send one, so the refusal reaches the fuzzer.
    const nul = smith.index(2) == 0;
    const session: []const u8 = if (nul) try arena.print("{s}\x00tail", .{parts[3]}) else parts[3];

    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.writeAll("{\"sessionId\":");
    try chat.writeJsonString(w, session);
    try w.writeAll(",\"prompt\":[");
    for (0..count) |at| {
        if (at != 0) try w.writeAll(",");
        const kind: PromptBlock = @fromBackingInt(@intCast(smith.index(std.enums.values(PromptBlock).len)));
        kinds[at] = kind;
        uris[at] = "";
        names[at] = "";
        texts[at] = "";
        switch (kind) {
            .text => {
                texts[at] = parts[2];
                try w.writeAll("{\"type\":\"text\",\"text\":");
                try chat.writeJsonString(w, parts[2]);
                try w.writeAll("}");
            },
            .link, .link_file => {
                // Half the links are the client's uri as it stands and half are
                // the same bytes under a local root, so the percent-decoding
                // path that hands the model a path its `read` can open is
                // reached with the fuzzer's bytes in it.
                const uri: []const u8 = if (kind == .link_file) try arena.print("file:///{s}", .{parts[0]}) else parts[0];
                uris[at] = uri;
                const with_name = smith.index(2) == 0;
                // A link with no name of its own is named by its uri, which is
                // the name the model sees for it.
                names[at] = if (with_name) parts[1] else uri;
                try w.writeAll("{\"type\":\"resource_link\",\"uri\":");
                try chat.writeJsonString(w, uri);
                if (with_name) {
                    try w.writeAll(",\"name\":");
                    try chat.writeJsonString(w, parts[1]);
                }
                try w.writeAll("}");
            },
            .resource_text => {
                uris[at] = parts[0];
                texts[at] = parts[2];
                try w.writeAll("{\"type\":\"resource\",\"resource\":{\"uri\":");
                try chat.writeJsonString(w, parts[0]);
                try w.writeAll(",\"text\":");
                try chat.writeJsonString(w, parts[2]);
                try w.writeAll("}}");
            },
            .resource_blob => {
                uris[at] = parts[0];
                try w.writeAll("{\"type\":\"resource\",\"resource\":{\"uri\":");
                try chat.writeJsonString(w, parts[0]);
                try w.writeAll(",\"blob\":\"AA==\"}}");
            },
            .resource_empty => {
                refused = true;
                try w.writeAll("{\"type\":\"resource\",\"resource\":{\"uri\":");
                try chat.writeJsonString(w, parts[0]);
                try w.writeAll("}}");
            },
            .image, .audio => {
                // The two kinds ACP defines that this agent advertises no
                // capability for. The data is never read, so the block is the
                // kind alone.
                refused = true;
                try w.writeAll("{\"type\":");
                try chat.writeJsonString(w, @tagName(kind));
                try w.writeAll("}");
            },
        }
    }
    try w.writeAll("]}");

    // The harness wrote the document, so a parse failure here is the harness
    // rather than the client's bytes.
    const params = std.json.parseFromSliceLeaky(std.json.Value, arena, aw.written(), .{}) catch
        return error.TestUnexpectedResult;

    const prompt = parsePrompt(arena, params) catch |err| switch (err) {
        error.InvalidParams => {
            // The only requests this file refuses are the ones holding a block
            // it cannot flatten, or a string field carrying the nul that would
            // cut it in two. A prompt of blocks it reads, with no nul in any of
            // them, is never refused, so a refusal here has to be one the
            // harness wrote.
            try std.testing.expect(refused or nul);
            return;
        },
        error.OutOfMemory => return err,
    };
    try std.testing.expect(!refused and !nul);

    // The same params twice: the parser holds no state, and the turn the model
    // reads cannot depend on how many prompts came before it.
    const again = try parsePrompt(arena, params);
    try std.testing.expectEqualStrings(prompt.text, again.text);

    var resources: usize = 0;
    var only_text = true;
    var want_text: std.ArrayList(u8) = .empty;
    defer want_text.deinit(std.testing.allocator);
    for (kinds[0..count], 0..) |kind, at| {
        if (kind != .text) only_text = false;
        switch (kind) {
            .text => {
                // Text blocks are the client's turn: concatenated in the order
                // it sent them, and never dropped, because a dropped block is a
                // turn the model answers without part of what was asked.
                try want_text.appendSlice(std.testing.allocator, texts[at]);
                if (texts[at].len != 0)
                    try std.testing.expect(std.mem.indexOf(u8, prompt.text, texts[at]) != null);
            },
            .link, .link_file => {
                resources += 1;
                try std.testing.expect(std.mem.indexOf(u8, prompt.text, uris[at]) != null);
                if (names[at].len != 0)
                    try std.testing.expect(std.mem.indexOf(u8, prompt.text, names[at]) != null);
                if (kind == .link_file) {
                    // A local file link reaches the model as the path its own
                    // tools can open, so the decoded spelling is in the turn
                    // and never only the `%XX` one. Reading the escapes back
                    // can only ever shorten a uri, so a link cannot grow the
                    // turn past the bytes the client sent.
                    const decoded = try chat.percentDecode(arena, uris[at]["file://".len..]);
                    try std.testing.expect(std.mem.indexOf(u8, prompt.text, decoded) != null);
                    try std.testing.expect(decoded.len <= uris[at].len);
                }
            },
            .resource_text => {
                resources += 1;
                try std.testing.expect(std.mem.indexOf(u8, prompt.text, uris[at]) != null);
                if (texts[at].len != 0)
                    try std.testing.expect(std.mem.indexOf(u8, prompt.text, texts[at]) != null);
            },
            .resource_blob => {
                resources += 1;
                try std.testing.expect(std.mem.indexOf(u8, prompt.text, uris[at]) != null);
            },
            // The refusal arms returned above: a prompt holding one is one this
            // file does not flatten at all.
            .resource_empty, .image, .audio => unreachable,
        }
    }
    // Nothing is dropped on the way out either: every resource block is named
    // in the turn the model reads. A text block's own bytes can spell the
    // marker, so this is the count the harness wrote and no fewer.
    try std.testing.expect(std.mem.count(u8, prompt.text, "[resource: ") >= resources);
    // A prompt of text and nothing else flattens to exactly the text the client
    // sent: no separator, no prefix and no rewrite is added between blocks.
    if (only_text) try std.testing.expectEqualStrings(want_text.items, prompt.text);
}

// A reply is matched to its request by id alone, so the id, the code, the
// message and any `data` are the whole answer. Each line is compared as the
// bytes a client parses rather than as fragments: a reply that dropped the
// message, left a quote in it unescaped, or wrote the error object outside the
// envelope still contains the id and the code the old checks looked for, so
// those checks passed on a reply a client could not read.
test "ACP results and errors keep the request id" {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const id = std.json.Value{ .integer = 7 };
    try writeResult(&w, id, "{\"sessionId\":\"s\"}");
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"sessionId\":\"s\"}}\n", w.buffered());
    var ebuf: [512]u8 = undefined;
    var ew: std.Io.Writer = .fixed(&ebuf);
    try writeErrorDataResponse(&ew, std.json.Value{ .string = "x" }, ErrorCode.invalid_params, "bad", null);
    try std.testing.expect(std.mem.indexOf(u8, ew.buffered(), "\"id\":\"x\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, ew.buffered(), "-32602") != null);
    var nbuf: [512]u8 = undefined;
    var nw: std.Io.Writer = .fixed(&nbuf);
    try writeErrorDataResponse(&nw, null, ErrorCode.invalid_request, "Invalid request", "{\"sessionId\":\"missing\"}");
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"Invalid request\"," ++
            "\"data\":{\"sessionId\":\"missing\"}}}\n",
        nw.buffered(),
    );
}

test "the tool arguments ride on the tool_call frame, once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const args = "{\"path\":\"a.txt\",\"content\":\"hello\"}";
    // The frame that opens the call carries the arguments, under the name ACP
    // gives them, so a client has them from the first update it reads.
    const initial = try toolUpdateJson(a, "s", "call-1", "write", args, .pending, "");
    try std.testing.expect(std.mem.indexOf(u8, initial, "\"sessionUpdate\":\"tool_call\"") != null);
    const raw = try std.fmt.allocPrint(a, "\"rawInput\":{s}", .{args});
    try std.testing.expect(std.mem.indexOf(u8, initial, raw) != null);
    // The status frames are updates to a call the client already holds, so the
    // arguments are not re-sent and not re-parsed: a call is emitted three
    // times, and a `write` streams the file it writes as its arguments.
    for ([_]ToolStatus{ .in_progress, .completed, .failed }) |status| {
        const update = try toolUpdateJson(a, "s", "call-1", "write", args, status, "output");
        try std.testing.expect(std.mem.indexOf(u8, update, "\"sessionUpdate\":\"tool_call_update\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, update, "\"rawInput\"") == null);
        try std.testing.expect(std.mem.indexOf(u8, update, args) == null);
        try std.testing.expect(std.mem.indexOf(u8, update, "\"content\":[{\"type\":\"content\"") != null);
    }
    // Arguments that are not a JSON value are left out of the one frame that
    // carries them, rather than written into the notification whole.
    const broken = try toolUpdateJson(a, "s", "call-2", "bash", "{\"command\": \"ls -", .pending, "");
    try std.testing.expect(std.mem.indexOf(u8, broken, "\"rawInput\"") == null);
}

test "ACP initialize advertises version, capabilities and the binary's own version" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const bytes = try initializeResultJson(arena.allocator(), "9.9.9");
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"protocolVersion\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"loadSession\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"microagent.dev/systemPrompt\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"version\":\"9.9.9\"") != null);
}

test "ACP config options name the same modes the session advertises" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var aw: std.Io.Writer.Allocating = .init(arena.allocator());
    defer aw.deinit();
    try writeConfigOptionsJson(&aw.writer, "model-x", &.{}, "auto");
    const bytes = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"currentValue\":\"auto\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"value\":\"auto\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"value\":\"code\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"currentValue\":\"model-x\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"value\":\"model-x\"") != null);
    var aw2: std.Io.Writer.Allocating = .init(arena.allocator());
    defer aw2.deinit();
    try writeConfigOptionsJson(&aw2.writer, "model-x", &.{}, "code");
    const code = aw2.written();
    try std.testing.expect(std.mem.indexOf(u8, code, "\"currentValue\":\"code\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "\"currentValue\":\"auto\"") == null);
    try std.testing.expectEqualStrings("code", parseMode("code").?);
    try std.testing.expectEqualStrings("auto", parseMode("auto").?);
    try std.testing.expect(parseMode("other") == null);
    const state = try sessionStateJson(arena.allocator(), "model-x", &.{}, "code");
    try std.testing.expect(std.mem.indexOf(u8, state, "\"currentModeId\":\"code\"") != null);
    var aw3: std.Io.Writer.Allocating = .init(arena.allocator());
    defer aw3.deinit();
    try writeModesJson(&aw3.writer, "other");
    const fallback = aw3.written();
    try std.testing.expect(std.mem.indexOf(u8, fallback, "\"currentModeId\":\"auto\"") != null);
}

test "ACP model option lists every configured model with the current one selected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var aw: std.Io.Writer.Allocating = .init(arena.allocator());
    defer aw.deinit();
    try writeConfigOptionsJson(&aw.writer, "b", &.{ "a", "b", "c" }, "auto");
    const bytes = aw.written();
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), bytes, .{});
    const model = parsed.array.items[1].object;
    try std.testing.expectEqualStrings("model", model.get("id").?.string);
    try std.testing.expectEqualStrings("b", model.get("currentValue").?.string);
    const options = model.get("options").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), options.len);
    for (options, [_][]const u8{ "a", "b", "c" }) |option, want| {
        try std.testing.expectEqualStrings(want, option.object.get("value").?.string);
        try std.testing.expectEqualStrings(want, option.object.get("name").?.string);
    }
}

/// Whether a frame nests `{}` or `[]` deeper than `max_frame_depth`, read
/// from its own bytes. The walk tracks strings, because a brace in one opens
/// nothing: only a structural byte raises the depth. That is the depth itself
/// for every frame the parse accepts, not a bound on it, so a frame the walk
/// clears is parsed once and nothing else. A frame past the ceiling is still
/// walked with a `Scanner` by the caller, so the refusal there is unchanged
/// and still lands before the parse that would have recursed. Same shape as
/// the MCP client's frame walk in `mcp.zig`.
fn exceedsFrameDepth(frame: []const u8) bool {
    var depth: usize = 0;
    var at: usize = 0;
    while (at < frame.len) {
        const c = frame[at];
        at += 1;
        switch (c) {
            '"' => {
                // Inside a string only a backslash or the closing quote can
                // change the read, so the next such byte is found as one span
                // rather than tested byte by byte. A backslash skips the byte
                // after it, which cannot close the string.
                while (at < frame.len) {
                    const next = std.mem.indexOfAny(u8, frame[at..], "\"\\") orelse {
                        at = frame.len;
                        break;
                    };
                    const sc = frame[at + next];
                    at += next + 1;
                    if (sc == '\\') at += 1 else break;
                }
            },
            '{', '[' => {
                depth +|= 1;
                if (depth > max_frame_depth) return true;
            },
            '}', ']' => depth -|= 1,
            else => {},
        }
    }
    return false;
}

/// The raw bytes of the top-level `"id"` number in an accepted frame, or
/// null when the walk cannot name them unambiguously. The frame has
/// already parsed, so strings are valid JSON and braces balance; the walk
/// only tracks nesting and string escapes far enough to find the one
/// top-level member whose decoded key is `id`. A key carrying escapes is
/// decoded minimally (enough to recognise `id`, including `\u0069`); any
/// doubt returns null and the caller keeps the parsed float.
fn rawFloatId(frame: []const u8) ?[]const u8 {
    var at: usize = 0;
    const skipWs = struct {
        fn f(bytes: []const u8, pos: *usize) void {
            while (pos.* < bytes.len and (bytes[pos.*] == ' ' or bytes[pos.*] == '\t' or bytes[pos.*] == '\n' or bytes[pos.*] == '\r')) pos.* += 1;
        }
    }.f;
    skipWs(frame, &at);
    if (at >= frame.len or frame[at] != '{') return null;
    at += 1;
    while (true) {
        skipWs(frame, &at);
        if (at >= frame.len) return null;
        if (frame[at] == '}') return null;
        if (frame[at] != '"') return null;
        const key_start = at + 1;
        // The closing quote is found as one span, as in `exceedsFrameDepth`:
        // a backslash skips the next byte, which cannot close the key, so
        // the search is for a quote or a backslash rather than a
        // byte-at-a-time test over a key the frame repeats on every request.
        var scan = key_start;
        while (scan < frame.len) {
            const next = std.mem.indexOfAny(u8, frame[scan..], "\"\\") orelse return null;
            scan += next;
            if (frame[scan] == '\\') {
                scan += 2;
                continue;
            }
            break;
        }
        if (scan >= frame.len) return null;
        const key_end = scan;
        const is_id = blk: {
            const raw_key = frame[key_start..key_end];
            if (std.mem.indexOfScalar(u8, raw_key, '\\') == null) break :blk std.mem.eql(u8, raw_key, "id");
            var cell: [2]u8 = undefined;
            var n: usize = 0;
            var i: usize = 0;
            while (i < raw_key.len) {
                const c = raw_key[i];
                var cp: u21 = c;
                if (c == '\\') {
                    i += 1;
                    if (i >= raw_key.len) return null;
                    switch (raw_key[i]) {
                        '"' => cp = '"',
                        '\\' => cp = '\\',
                        '/' => cp = '/',
                        'b' => cp = 8,
                        'f' => cp = 12,
                        'n' => cp = '\n',
                        'r' => cp = '\r',
                        't' => cp = '\t',
                        'u' => {
                            if (i + 4 >= raw_key.len) return null;
                            cp = std.fmt.parseInt(u21, raw_key[i + 1 .. i + 5], 16) catch return null;
                            i += 4;
                        },
                        else => return null,
                    }
                }
                if (cp > 0x7f or n >= 2) break :blk false;
                cell[n] = @intCast(cp);
                n += 1;
                i += 1;
            }
            break :blk n == 2 and std.mem.eql(u8, cell[0..], "id");
        };
        at = key_end + 1;
        skipWs(frame, &at);
        if (at >= frame.len or frame[at] != ':') return null;
        at += 1;
        skipWs(frame, &at);
        if (at >= frame.len) return null;
        if (is_id) {
            const start = at;
            if (frame[at] == '-' or (frame[at] >= '0' and frame[at] <= '9')) {
                while (at < frame.len and (frame[at] == '-' or frame[at] == '+' or frame[at] == '.' or frame[at] == 'e' or frame[at] == 'E' or (frame[at] >= '0' and frame[at] <= '9'))) at += 1;
                if (at == start) return null;
                return frame[start..at];
            }
            return null;
        }
        switch (frame[at]) {
            '"' => {
                at += 1;
                while (at < frame.len) {
                    const next = std.mem.indexOfAny(u8, frame[at..], "\"\\") orelse return null;
                    at += next;
                    if (frame[at] == '\\') {
                        at += 2;
                        continue;
                    }
                    at += 1;
                    break;
                } else return null;
            },
            '{', '[' => {
                var depth: usize = 0;
                while (at < frame.len) {
                    const c = frame[at];
                    at += 1;
                    if (c == '"') {
                        while (at < frame.len) {
                            const next = std.mem.indexOfAny(u8, frame[at..], "\"\\") orelse return null;
                            at += next;
                            if (frame[at] == '\\') {
                                at += 2;
                                continue;
                            }
                            at += 1;
                            break;
                        } else return null;
                        continue;
                    }
                    if (c == '{' or c == '[') depth +|= 1;
                    if (c == '}' or c == ']') {
                        depth -|= 1;
                        if (depth == 0) break;
                    }
                } else return null;
            },
            else => {
                while (at < frame.len and frame[at] != ',' and frame[at] != '}') at += 1;
            },
        }
        skipWs(frame, &at);
        if (at < frame.len and frame[at] == ',') {
            at += 1;
            continue;
        }
        return null;
    }
}

pub fn parseRequest(allocator: std.mem.Allocator, frame_in: []const u8) !Request {
    // A client that writes its frames through a BOM-emitting writer puts the
    // mark ahead of the first frame only: the JSON parser refuses it there, so
    // the session died on its first message. It is not JSON whitespace, but it
    // is not content either, and a mark mid-stream stays an error.
    const frame = chat.stripBom(frame_in);
    // Depth first, from the bytes, then one parse: a `Scanner` walk ahead of
    // the parse tokenized every frame twice, and frames arrive per prompt and
    // per chunk-sized control message on this connection. A frame the byte
    // walk reads as too deep goes to the scanner, which names the same
    // refusal (or the syntax error, for bytes that are not JSON at all) the
    // old walk did, before any parse recurses.
    if (exceedsFrameDepth(frame)) {
        var scanner = std.json.Scanner.initCompleteInput(allocator, frame);
        defer scanner.deinit();
        while (try scanner.next() != .end_of_document) {
            if (scanner.stackHeight() > max_frame_depth) return error.FrameTooDeep;
        }
    }
    var value = try std.json.parseFromSliceLeaky(std.json.Value, allocator, frame, .{});
    if (value != .object) return error.InvalidRequest;
    // A float-spelled id has already been rounded to binary by the parse:
    // `1e-400` reads as 0.0 and `-0.0` prints back as `-0`, so two distinct
    // numbers the client sent would answer with one wrong reply id and the
    // client would wait on a response that never matches. Keep the exact
    // digits sent, the same way a past-i64 integer already rides as a
    // `.number_string`; the walk fails soft to the parsed float whenever
    // it cannot name the id unambiguously.
    if (value.object.get("id")) |id_field| {
        if (id_field == .float) {
            if (rawFloatId(frame)) |raw| {
                const kept = allocator.dupe(u8, raw) catch raw;
                const id_value = value.object.getEntry("id").?;
                id_value.value_ptr.* = .{ .number_string = kept };
            }
        }
    }
    const object = value.object;
    const version = object.get("jsonrpc") orelse return error.InvalidRequest;
    if (version != .string or !std.mem.eql(u8, version.string, "2.0")) return error.InvalidRequest;
    const method = object.get("method") orelse return error.InvalidRequest;
    if (method != .string or hasNul(method.string)) return error.InvalidRequest;
    const id = object.get("id");
    if (id) |v| switch (v) {
        // A JSON number id is not only the integer spelling: `1.5` and
        // `1e2` parse as `.float`, and an integer past `i64` as
        // `.number_string`. All three are the number ids JSON-RPC allows,
        // and `writeId` echoes each back so the reply matches the request;
        // refusing them answered a valid request with an unmatched null id.
        .string, .integer, .float, .number_string, .null => {},
        else => return error.InvalidRequest,
    };
    const params = object.get("params");
    if (params) |v| switch (v) {
        .object, .array, .null => {},
        else => return error.InvalidRequest,
    };
    return .{ .id = id, .method = method.string, .params = params };
}

test "ACP session reads an omitted mcpServers list as no servers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // ACP's schema requires the field, but a client with no servers to offer
    // should not have to send a list it does not use: the omission connects
    // none, exactly as an empty list does.
    const value = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"cwd":"/tmp"}
    , .{});
    const session = try parseNewSession(a, value);
    try std.testing.expectEqualStrings("/tmp", session.cwd);
    try std.testing.expectEqual(@as(usize, 0), session.servers.len);
    try std.testing.expectEqual(@as(usize, 0), session.mcp_servers.len);
    const empty = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"cwd":"/tmp","mcpServers":[]}
    , .{});
    try std.testing.expectEqual(@as(usize, 0), (try parseNewSession(a, empty)).servers.len);
    // An explicit null is not the omitted list: the field's type is an array.
    const nulled = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"cwd":"/tmp","mcpServers":null}
    , .{});
    try std.testing.expectError(error.InvalidParams, parseNewSession(a, nulled));
}

test "ACP reads only its own system prompt metadata" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = .{
        .{ "{\"cwd\":\"/tmp\",\"_meta\":null}", "" },
        .{ "{\"cwd\":\"/tmp\",\"_meta\":{\"other/systemPrompt\":\"ignore\"}}", "" },
        .{ "{\"cwd\":\"/tmp\",\"_meta\":{\"microagent.dev/systemPrompt\":\"Use a short answer.\"}}", "Use a short answer." },
    };
    inline for (cases) |case| {
        const params = try std.json.parseFromSliceLeaky(std.json.Value, a, case[0], .{});
        try std.testing.expectEqualStrings(case[1], (try parseNewSession(a, params)).system_prompt);
    }
    const bad = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"cwd":"/tmp","_meta":{"microagent.dev/systemPrompt":false}}
    , .{});
    try std.testing.expectError(error.InvalidParams, parseNewSession(a, bad));
}

// The frame the streaming path writes is the same frame the builder would
// have: the envelope, the params and the newline, byte for byte. A client
// cannot tell which of the two wrote it, so the reuse behind the writer is
// invisible on the wire.
test "a notification frame writer and the params builder write the same bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const params = try messageUpdateJson(a, "session/1", .agent_message_chunk, "he said \"hi\"\n");
    var whole: std.Io.Writer.Allocating = .init(a);
    try writeNotification(&whole.writer, "session/update", params);
    var frame: std.Io.Writer.Allocating = .init(a);
    try writeMessageUpdateNotification(&frame.writer, "session/1", .agent_message_chunk, "he said \"hi\"\n");
    const frame_bytes = frame.written();
    try std.testing.expectEqualStrings(whole.written(), frame_bytes);
    try std.testing.expectEqual('\n', frame_bytes[frame_bytes.len - 1]);

    var tool_whole: std.Io.Writer.Allocating = .init(a);
    try writeNotification(&tool_whole.writer, "session/update", try toolUpdateJson(a, "session/1", "call/1", "read", "{\"path\":\"a.zig\"}", .completed, "file text"));
    var tool_frame: std.Io.Writer.Allocating = .init(a);
    try writeToolUpdateNotification(&tool_frame.writer, a, "session/1", "call/1", "read", "{\"path\":\"a.zig\"}", .completed, "file text");
    try std.testing.expectEqualStrings(tool_whole.written(), tool_frame.written());

    // One line of JSON, ending where the frame ends rather than where a
    // previous frame in the same buffer left off.
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, frame_bytes, .{});
    try std.testing.expectEqualStrings("2.0", parsed.object.get("jsonrpc").?.string);
    try std.testing.expectEqualStrings("session/update", parsed.object.get("method").?.string);
}

// `session/new` and `session/prompt` are the two client frames that carry
// structured params: a directory, one entry per MCP server the run will start,
// and the blocks a prompt is flattened from. The envelope around them is
// fuzzed above, which stops at `params`; what a client puts inside it is read
// only by the parsers here, and a mistake in one of them is a run started in
// the wrong directory, a child process spawned from a command line nobody
// wrote, or a server skipped with a line on stderr instead of a session
// answered. `fuzzSessionParams` and `fuzzPromptParams` above build each field
// from a template; these splice the fuzzer's raw bytes into the params instead,
// and hold every accepted shape to the properties the callers rely on whether
// or not it crashed.
//
// `std.testing.fuzz` runs these corpora on every `zig build test`, and through
// the fuzzer's mutations when the test binary is built in fuzz mode.
const session_params_corpus = [_][]const u8{
    "",
    "{",
    "[]",
    "null",
    "\"cwd\"",
    "{}",
    \\{"cwd":"/tmp","mcpServers":[]}
    \\{"cwd":"/tmp","mcpServers":[{"name":"tools","command":"/bin/server","args":["--stdio"],"env":[{"name":"KEY","value":"secret"}]}]}
    \\{"cwd":"/workspace","mcpServers":[{"type":"stdio","name":"s","command":"/bin/s","args":[]}]}
    \\{"cwd":"/workspace","additionalDirectories":["/tmp/shared"],"mcpServers":[{"type":"http","name":"remote","url":"https://example.test/mcp","headers":[{"name":"Authorization","value":"Bearer token"}]}]}
    \\{"cwd":"/workspace","mcpServers":[{"type":"http","name":"remote","url":"https://example.test/mcp","headers":[{"name":"X-Api-Key","value":"k"}]}]}
    \\{"cwd":"/workspace","mcpServers":[{"type":"sse","name":"events","url":"https://example.test/sse"}]}
    \\{"cwd":"relative","mcpServers":[]}
    \\{"cwd":"/tmp"}
    \\{"cwd":"/tmp","mcpServers":{}}
    \\{"cwd":"/tmp","mcpServers":[{}]}
    \\{"cwd":"/tmp","mcpServers":[{"name":"","command":"/bin/s","args":[]}]}
    \\{"cwd":"/tmp","mcpServers":[{"name":"a__b","command":"/bin/s","args":[]}]}
    \\{"cwd":"/tmp","mcpServers":[{"name":"n","command":"","args":[]}]}
    \\{"cwd":"/tmp","mcpServers":[{"name":"n","command":"/bin/s","args":"--stdio"}]}
    \\{"cwd":"/tmp","mcpServers":[{"name":"n","command":"/bin/s","args":[1,null,"ok"]}]}
    \\{"cwd":"/tmp","mcpServers":[{"name":"n","command":"/bin/s","args":[],"env":[{"name":"A=B","value":"x"}]}]}
    \\{"cwd":"/tmp","mcpServers":[{"name":"n","command":"/bin/s","args":[],"env":[{"name":"K","value":"v"},{"name":7,"value":"v"}]}]}
    \\{"cwd":"/tmp","mcpServers":[{"name":"n","command":"/bin/s","args":[],"env":{}}]}
    \\{"cwd":"/tmp","mcpServers":[{"type":"grpc","name":"n","command":"/bin/s","args":[]}]}
    \\{"cwd":"/tmp","mcpServers":[{"type":"http","name":"r","url":"","headers":[]}]}
    \\{"cwd":"/tmp","mcpServers":[{"type":"http","name":"r","url":"https://e.test/mcp","headers":[{"name":"X-Key:","value":"v"}]}]}
    \\{"cwd":"/tmp","mcpServers":[{"type":"http","name":"r","url":"https://e.test/mcp","headers":[{"name":"X-Key","value":"a\r\nHost: b"}]}]}
    \\{"cwd":"/tmp","mcpServers":[{"type":"http","name":"r","url":"https://e.test/mcp","headers":[{"name":"X Key","value":"v"}]}]}
    \\{"cwd":"/tmp","mcpServers":[{"type":"http","name":"r","url":"https://e.test/mcp","headers":[{"name":"X-Key","value":"a\u001bb"}]}]}
    \\{"cwd":"/tmp","mcpServers":[{"type":"http","name":"r","url":"https://e.test/mcp","headers":[{"name":"Content-Type","value":"application/json"},{"name":"X-Extra","value":"1"}]}]}
    \\{"cwd":"/tmp","additionalDirectories":["relative","/tmp/ok"],"mcpServers":[]}
    \\{"cwd":"/tmp","additionalDirectories":"/tmp","mcpServers":[]}
    \\{"cwd":"/tmp\u0000/x","mcpServers":[]}
    \\{"cwd":"C:\\\\tmp","mcpServers":[]}
    \\{"cwd":"/tmp","mcpServers":[{"name":"n","command":"/bin/s","args":[],"env":[{"name":"K","value":"v"}],"extra":{"deep":[1,{"a":[]}]}}]}
    \\{"cwd":"/tmp","mcpServers":[{"name":"\u001b[31mred","command":"/bin/s","args":["\u0000"]}]}
    \\{"cwd":"/tmp","mcpServers":[{"name":"n","command":"/bin/s","args":[]}]} trailing
    \\{"cwd":"/tmp","mcpServers":[{"name":"n","command":"/bin/s","args":[]}]}{"cwd":"/"}
};

test "a fuzzed session/new names a directory and entries the run can act on" {
    try std.testing.fuzz({}, fuzzSplicedSessionParams, .{ .corpus = &session_params_corpus });
}

fn fuzzSplicedSessionParams(_: void, smith: *std.testing.Smith) !void {
    var raw: [16 * 1024]u8 = undefined;
    const bytes: []const u8 = if (smith.in) |seed| seed else raw[0..smith.slice(&raw)];

    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    // Params are what `parseRequest` handed on, which is a value built from a
    // document no deeper than `max_frame_depth`. Bytes that are not one are
    // spliced into every field an entry has instead, so a mutated brace costs
    // the run a different shape rather than the walk inside `parseMcpServer`.
    const params = paramsValue(arena, bytes) orelse try splicedSessionParams(arena, bytes);

    const session = parseNewSession(arena, params) catch |err| switch (err) {
        // The refusal a caller answers with `-32602`. Params this parser could
        // not read are params it cannot read a second time, so a refusal that
        // depended on when it was asked is a frame two runs disagree on.
        error.InvalidParams => {
            try std.testing.expectError(error.InvalidParams, parseNewSession(arena, params));
            return;
        },
        else => return err,
    };

    // The directory is the one the run switches to before it does anything
    // else: absolute, and free of the byte that would end it inside a syscall.
    try std.testing.expect(std.fs.path.isAbsolute(session.cwd));
    try std.testing.expect(std.mem.indexOfScalar(u8, session.cwd, 0) == null);

    // Two views of one list. A caller indexes `mcp_servers` beside `servers`,
    // so one that is shorter than the other hands a caller another server's
    // transport, or reads past the end.
    try std.testing.expectEqual(session.servers.len, session.mcp_servers.len);

    // The roots a session may touch are the paths its tools open, so each is
    // one an absolute open can take and nothing else.
    for (session.additional_directories) |dir| {
        try std.testing.expect(std.fs.path.isAbsolute(dir));
        try std.testing.expect(std.mem.indexOfScalar(u8, dir, 0) == null);
    }

    for (session.mcp_servers, session.servers) |server, entry| {
        const transport = server.transport;
        try std.testing.expectEqualStrings(server.entry.name, entry.name);
        try std.testing.expectEqualStrings(server.entry.command, entry.command);

        // A name is what the server is reported under and the half of every
        // exposed tool name that says which server owns it.
        try std.testing.expect(entry.name.len != 0);
        try std.testing.expect(std.mem.indexOfScalar(u8, entry.name, 0) == null);
        switch (transport) {
            .stdio => {
                // The child's argv, which a NUL would cut short: the command
                // would run as a prefix of itself, and an argument would reach
                // it looking like the one before.
                try std.testing.expect(entry.command.len != 0);
                try std.testing.expect(std.mem.indexOfScalar(u8, entry.command, 0) == null);
                try std.testing.expectEqual(@as(usize, 0), entry.url.len);
                for (entry.args) |arg| try std.testing.expect(std.mem.indexOfScalar(u8, arg, 0) == null);
                // The variables the child is handed on top of the scrubbed
                // environment: a key with an `=` in it is a second variable
                // smuggled past the name the entry spells.
                for (entry.env) |pair| {
                    try std.testing.expect(pair[0].len != 0);
                    try std.testing.expect(std.mem.indexOfScalar(u8, pair[0], '=') == null);
                    try std.testing.expect(std.mem.indexOfScalar(u8, pair[0], 0) == null);
                    try std.testing.expect(std.mem.indexOfScalar(u8, pair[1], 0) == null);
                }
            },
            .http, .sse => {
                // The header list this build sends, with the key header it
                // always has: a name or a value carrying a line break is a
                // second request spliced into the first.
                try std.testing.expect(entry.url.len != 0);
                try std.testing.expect(std.mem.indexOfScalar(u8, entry.url, 0) == null);
                try std.testing.expect(entry.api_key_header.len != 0);
                try std.testing.expect(std.mem.indexOfAny(u8, entry.api_key_header, ":\r\n\x00") == null);
                for (entry.headers) |header| {
                    try std.testing.expect(header[0].len != 0);
                    try std.testing.expect(std.mem.indexOfAny(u8, header[0], ":\r\n\x00") == null);
                    try std.testing.expect(std.mem.indexOfAny(u8, header[1], "\r\n\x00") == null);
                }
            },
        }
    }

    // The same params read twice name the same session: this parser holds no
    // state across calls, and a client that reconnects with the frame it sent
    // once gets the session it asked for rather than the last one's shape.
    const twice = try parseNewSession(arena, params);
    try std.testing.expectEqualStrings(session.cwd, twice.cwd);
    try std.testing.expectEqual(session.servers.len, twice.servers.len);
    try std.testing.expectEqual(session.additional_directories.len, twice.additional_directories.len);
    for (session.servers, twice.servers) |first, second| try std.testing.expectEqualStrings(first.name, second.name);
}

/// The bytes in every member of a `session/new`, for a seed that is not a
/// document. A fuzzer that only ever produced params objects would stop at the
/// first mutated brace, never reaching the checks the entries are held to.
fn splicedSessionParams(arena: std.mem.Allocator, bytes: []const u8) !std.json.Value {
    var jb = chat.JsonBuf.init(arena);
    const w = jb.writer();
    try w.writeAll("{\"cwd\":");
    try chat.writeJsonString(w, bytes);
    try w.writeAll(",\"mcpServers\":[{\"name\":");
    try chat.writeJsonString(w, bytes);
    try w.writeAll(",\"command\":");
    try chat.writeJsonString(w, bytes);
    try w.writeAll(",\"args\":[");
    try chat.writeJsonString(w, bytes);
    try w.writeAll("],\"env\":[{\"name\":");
    try chat.writeJsonString(w, bytes);
    try w.writeAll(",\"value\":");
    try chat.writeJsonString(w, bytes);
    try w.writeAll("}]},{\"type\":\"http\",\"name\":");
    try chat.writeJsonString(w, bytes);
    try w.writeAll(",\"url\":");
    try chat.writeJsonString(w, bytes);
    try w.writeAll(",\"headers\":[{\"name\":");
    try chat.writeJsonString(w, bytes);
    try w.writeAll(",\"value\":");
    try chat.writeJsonString(w, bytes);
    try w.writeAll("}]}],\"additionalDirectories\":[");
    try chat.writeJsonString(w, bytes);
    try w.writeAll("]}");
    return std.json.parseFromSliceLeaky(std.json.Value, arena, jb.items(), .{});
}

const prompt_params_corpus = [_][]const u8{
    "",
    "{",
    "[]",
    "null",
    "{}",
    \\{"sessionId":"s","prompt":[]}
    \\{"sessionId":"s","prompt":[{"type":"text","text":"hello"}]}
    \\{"sessionId":"s","prompt":[{"type":"text","text":"a"},{"type":"text","text":"b"}]}
    \\{"sessionId":"s","prompt":[{"type":"resource_link","uri":"file:///tmp/a","name":"a"}]}
    \\{"sessionId":"s","prompt":[{"type":"resource_link","uri":"file:///tmp/caf%C3%A9%20r%C3%A9sum%C3%A9.txt","name":"a"}]}
    \\{"sessionId":"s","prompt":[{"type":"resource_link","uri":"https://example.test/a%20b"}]}
    \\{"sessionId":"s","prompt":[{"type":"resource","resource":{"uri":"file:///tmp/b","text":"body"}}]}
    \\{"sessionId":"s","prompt":[{"type":"resource","resource":{"uri":"file:///tmp/b","blob":"AA=="}}]}
    \\{"sessionId":"s","prompt":[{"type":"resource","resource":{"uri":"file:///tmp/b"}}]}
    \\{"sessionId":"s","prompt":[{"type":"image","mimeType":"image/png","data":"AA=="}]}
    \\{"sessionId":"s","prompt":[{"type":"audio","mimeType":"audio/wav","data":"AA=="}]}
    \\{"sessionId":"s","prompt":[{"type":"text"}]}
    \\{"sessionId":"s","prompt":[{"text":"no type"}]}
    \\{"sessionId":"s","prompt":["bare"]}
    \\{"sessionId":"s","prompt":"not an array"}
    \\{"sessionId":7,"prompt":[]}
    \\{"prompt":[]}
    \\{"sessionId":"s","prompt":[{"type":"text","text":"has\u0000nul"}]}
    \\{"sessionId":"s","prompt":[{"type":"text","text":""},{"type":"text","text":"\u001b[31m"}]}
    \\{"sessionId":"s","prompt":[{"type":"resource_link","uri":"file:///%"}]}
    \\{"sessionId":"s","prompt":[{"type":"resource_link","uri":"file:///%zz%2"}]}
    \\{"sessionId":"s","prompt":[{"type":"resource_link","uri":"file:///tmp/%00"}]}
    \\{"sessionId":"s","prompt":[{"type":"resource","resource":{"uri":"file:///tmp/b","text":"x","blob":"AA=="}}]}
    \\{"sessionId":"s","prompt":[{"type":"text","text":"caf\u00e9 \u65e5\u8a00"},{"type":"resource_link","uri":"file:///tmp/b"}]}
    \\{"sessionId":"s","prompt":[{"type":"text","text":"x"}],"extra":{"deep":[1,{"a":[]}]}}
    \\{"sessionId":"s","prompt":[{"type":"text","text":"x"}]} trailing
    \\{"sessionId":"s","prompt":[{"type":"text","text":"x"}]}{"sessionId":"t"}
};

test "a fuzzed prompt keeps every block the client attached, whole" {
    try std.testing.fuzz({}, fuzzSplicedPromptParams, .{ .corpus = &prompt_params_corpus });
}

fn fuzzSplicedPromptParams(_: void, smith: *std.testing.Smith) !void {
    var raw: [16 * 1024]u8 = undefined;
    const bytes: []const u8 = if (smith.in) |seed| seed else raw[0..smith.slice(&raw)];

    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const params = paramsValue(arena, bytes) orelse try splicedPromptParams(arena, bytes);

    const prompt = parsePrompt(arena, params) catch |err| switch (err) {
        // Text and `resource_link` are the blocks this build advertises. An
        // image, an audio block or a prompt that is not a block is refused
        // with `-32602`, and the same params are refused again.
        error.InvalidParams => {
            try std.testing.expectError(error.InvalidParams, parsePrompt(arena, params));
            return;
        },
        else => return err,
    };

    const blocks = params.object.get("prompt").?.array.items;
    var given: usize = 0;
    for (blocks) |block| {
        const kind = try stringField(block, "type");
        if (std.mem.eql(u8, kind, "text")) {
            // A text block is the prompt: what the client wrote is what the
            // model reads, with nothing cut.
            const text = try stringField(block, "text");
            try std.testing.expect(std.mem.indexOf(u8, prompt.text, text) != null);
            given += text.len;
            continue;
        }
        if (std.mem.eql(u8, kind, "resource_link")) {
            const uri = try stringField(block, "uri");
            try std.testing.expect(std.mem.indexOf(u8, prompt.text, uri) != null);
            if (std.mem.startsWith(u8, uri, "file:///")) {
                // The decoded path is the name this run's tools can open, and
                // the URI stays beside it so the two spellings of one link are
                // both in front of the model.
                const shown = try chat.percentDecode(arena, uri["file://".len..]);
                try std.testing.expect(shown.len <= uri.len);
                try std.testing.expect(std.mem.indexOf(u8, prompt.text, shown) != null);
            }
            given += uri.len;
            continue;
        }
        if (std.mem.eql(u8, kind, "resource")) {
            const resource = block.object.get("resource").?;
            const uri = try stringField(resource, "uri");
            try std.testing.expect(std.mem.indexOf(u8, prompt.text, uri) != null);
            // A text resource carries its bytes; a blob is named by its uri and
            // its size instead of spending the context on base64 the model
            // cannot read.
            if (resource.object.get("text")) |text_value| {
                try std.testing.expect(std.mem.indexOf(u8, prompt.text, text_value.string) != null);
                given += text_value.string.len;
            }
            continue;
        }
        // Every accepted block is one of the three above, so a kind this
        // harness does not know is an acceptance `parsePrompt` does not make.
        return error.TestUnexpectedResult;
    }

    // Nothing accepted is dropped and nothing is invented: the flattening
    // carries at least the text and URIs it was given, and it is a flattening
    // of the blocks rather than a copy of the params object. An accepted
    // prompt with no blocks carries nothing, so the floor only binds when a
    // block was actually checked above.
    try std.testing.expect(blocks.len == 0 or given > 0 or prompt.text.len != 0);
    try std.testing.expect(prompt.text.len >= given);
    try std.testing.expect(prompt.text.len <= paramsTextBound(arena, params));

    // The same params read twice flatten to the same text: the parser keeps no
    // state across calls, so a prompt sent twice reaches the model the same
    // way.
    const twice = try parsePrompt(arena, params);
    try std.testing.expectEqualStrings(prompt.text, twice.text);
}

/// An upper bound on the text one prompt can flatten to, counted from the
/// params themselves: every string under `prompt` can appear in the answer at
/// most twice (the decoded path and the URI it came from), and the brackets
/// and labels this parser writes around one string are under 128 bytes. A
/// flattening that grew a string it was given, or carried the whole object it
/// was handed, is past this.
fn paramsTextBound(arena: std.mem.Allocator, params: std.json.Value) usize {
    var total: usize = 0;
    var stack: std.ArrayList(std.json.Value) = .empty;
    stack.append(arena, params) catch return std.math.maxInt(usize);
    while (stack.pop()) |value| switch (value) {
        .string => |s| total +|= (2 *| s.len) +| 128,
        .array => |a| stack.appendSlice(arena, a.items) catch return std.math.maxInt(usize),
        .object => |o| {
            var it = o.iterator();
            while (it.next()) |entry| stack.append(arena, entry.value_ptr.*) catch return std.math.maxInt(usize);
        },
        else => {},
    };
    return total;
}

/// The bytes in every block a `session/prompt` can carry, for a seed that is
/// not a document. The bytes reach a text block, a link's URI and a resource's
/// URI and text, so one seed covers the three arms `parsePrompt` flattens.
fn splicedPromptParams(arena: std.mem.Allocator, bytes: []const u8) !std.json.Value {
    var jb = chat.JsonBuf.init(arena);
    const w = jb.writer();
    try w.writeAll("{\"sessionId\":");
    try chat.writeJsonString(w, bytes);
    try w.writeAll(",\"prompt\":[{\"type\":\"text\",\"text\":");
    try chat.writeJsonString(w, bytes);
    try w.writeAll("},{\"type\":\"resource_link\",\"uri\":");
    try chat.writeJsonString(w, bytes);
    try w.writeAll("},{\"type\":\"resource\",\"resource\":{\"uri\":");
    try chat.writeJsonString(w, bytes);
    try w.writeAll(",\"text\":");
    try chat.writeJsonString(w, bytes);
    try w.writeAll("}}]}");
    return std.json.parseFromSliceLeaky(std.json.Value, arena, jb.items(), .{});
}

/// The params a frame carries, or null for bytes the envelope parser refuses
/// before this one sees them. The depth cap is the envelope's: a
/// `std.json.Value` is built on the stack, and a document nested past
/// `max_frame_depth` never reaches these parsers.
fn paramsValue(arena: std.mem.Allocator, bytes: []const u8) ?std.json.Value {
    var scanner = std.json.Scanner.initCompleteInput(arena, bytes);
    defer scanner.deinit();
    while (true) {
        const token = scanner.next() catch return null;
        if (token == .end_of_document) break;
        if (scanner.stackHeight() > max_frame_depth) return null;
    }
    return std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch null;
}
