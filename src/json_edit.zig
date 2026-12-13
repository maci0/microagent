const std = @import("std");

pub const Op = enum {
    get,
    set,
    delete,
    append,
};

pub const Error = error{
    InvalidPointer,
    PathNotFound,
    TypeMismatch,
    InvalidJson,
    MissingValue,
} || std.mem.Allocator.Error;

/// Decodes a single RFC 6901 JSON Pointer reference token (`~1` -> `/`, `~0` -> `~`).
/// Uses a fast copy path when no `~` escape sequence is present.
pub fn decodePointerToken(allocator: std.mem.Allocator, raw: []const u8) (error{InvalidPointer} || std.mem.Allocator.Error)![]u8 {
    if (std.mem.indexOfScalar(u8, raw, '~') == null) {
        return allocator.dupe(u8, raw);
    }

    var out = try allocator.alloc(u8, raw.len);
    errdefer allocator.free(out);

    var write_idx: usize = 0;
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '~') {
            if (i + 1 >= raw.len) return error.InvalidPointer;
            switch (raw[i + 1]) {
                '0' => out[write_idx] = '~',
                '1' => out[write_idx] = '/',
                else => return error.InvalidPointer,
            }
            write_idx += 1;
            i += 2;
        } else {
            out[write_idx] = raw[i];
            write_idx += 1;
            i += 1;
        }
    }

    if (write_idx == out.len) return out;
    return allocator.realloc(out, write_idx);
}

/// Fast internal decoder that returns `raw` directly without allocating when no `~` is present.
fn decodePointerTokenBorrowed(allocator: std.mem.Allocator, raw: []const u8) (error{InvalidPointer} || std.mem.Allocator.Error)![]const u8 {
    if (std.mem.indexOfScalar(u8, raw, '~') == null) return raw;
    return decodePointerToken(allocator, raw);
}

/// Parses an RFC 6901 array index (`"0"` or `[1-9][0-9]*`).
fn parseArrayIndex(token: []const u8) error{InvalidPointer}!usize {
    if (token.len == 0) return error.InvalidPointer;
    if (token.len > 1 and token[0] == '0') return error.InvalidPointer;
    for (token) |c| {
        if (c < '0' or c > '9') return error.InvalidPointer;
    }
    return std.fmt.parseInt(usize, token, 10) catch return error.InvalidPointer;
}

fn parseJsonValue(allocator: std.mem.Allocator, text: []const u8) Error!std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, allocator, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJson,
    };
}

fn serializeJson(allocator: std.mem.Allocator, value: std.json.Value, trailing_newline: bool) std.mem.Allocator.Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();

    std.json.Stringify.value(value, .{ .whitespace = .indent_2 }, &aw.writer) catch return error.OutOfMemory;
    if (trailing_newline) {
        aw.writer.writeByte('\n') catch return error.OutOfMemory;
    }
    return aw.toOwnedSlice();
}

/// Resolves a non-empty RFC 6901 pointer (or empty string for root) to a mutable pointer within `root`.
fn resolveValuePtr(allocator: std.mem.Allocator, root: *std.json.Value, pointer: []const u8) Error!*std.json.Value {
    if (pointer.len == 0) return root;
    if (pointer[0] != '/') return error.InvalidPointer;

    var cur = root;
    var it = std.mem.splitScalar(u8, pointer[1..], '/');
    while (it.next()) |raw_token| {
        const token = try decodePointerTokenBorrowed(allocator, raw_token);
        switch (cur.*) {
            .object => |*obj| {
                cur = obj.getPtr(token) orelse return error.PathNotFound;
            },
            .array => |*arr| {
                if (std.mem.eql(u8, token, "-")) return error.PathNotFound;
                const idx = try parseArrayIndex(token);
                if (idx >= arr.items.len) return error.PathNotFound;
                cur = &arr.items[idx];
            },
            else => return error.TypeMismatch,
        }
    }
    return cur;
}

const ParentAndToken = struct {
    parent: *std.json.Value,
    raw_token: []const u8,
};

fn resolveParent(allocator: std.mem.Allocator, root: *std.json.Value, pointer: []const u8) Error!ParentAndToken {
    if (pointer.len == 0 or pointer[0] != '/') return error.InvalidPointer;
    const last_slash = std.mem.lastIndexOfScalar(u8, pointer, '/').?;
    const parent_pointer = pointer[0..last_slash];
    const raw_token = pointer[last_slash + 1 ..];
    const parent = try resolveValuePtr(allocator, root, parent_pointer);
    return .{
        .parent = parent,
        .raw_token = raw_token,
    };
}

/// Reads or edits JSON documents using RFC 6901 JSON Pointer syntax.
///
/// Uses `std.json.parseFromSliceLeaky`; callers should pass an arena allocator.
pub fn editJson(
    allocator: std.mem.Allocator,
    json_text: []const u8,
    op: Op,
    pointer: []const u8,
    value_json: ?[]const u8,
) Error![]u8 {
    if (pointer.len > 0 and pointer[0] != '/') return error.InvalidPointer;

    var root = try parseJsonValue(allocator, json_text);

    switch (op) {
        .get => {
            const target = try resolveValuePtr(allocator, &root, pointer);
            return serializeJson(allocator, target.*, false);
        },
        .set => {
            const val_text = value_json orelse return error.MissingValue;
            const new_val = try parseJsonValue(allocator, val_text);

            if (pointer.len == 0) {
                root = new_val;
                return serializeJson(allocator, root, true);
            }

            const resolved = try resolveParent(allocator, &root, pointer);
            switch (resolved.parent.*) {
                .object => |*obj| {
                    const key = try decodePointerToken(allocator, resolved.raw_token);
                    try obj.put(allocator, key, new_val);
                },
                .array => |*arr| {
                    const token = try decodePointerTokenBorrowed(allocator, resolved.raw_token);
                    if (std.mem.eql(u8, token, "-")) {
                        try arr.append(new_val);
                    } else {
                        const idx = try parseArrayIndex(token);
                        if (idx >= arr.items.len) return error.PathNotFound;
                        arr.items[idx] = new_val;
                    }
                },
                else => return error.TypeMismatch,
            }
            return serializeJson(allocator, root, true);
        },
        .delete => {
            if (pointer.len == 0) return error.InvalidPointer;

            const resolved = try resolveParent(allocator, &root, pointer);
            const token = try decodePointerTokenBorrowed(allocator, resolved.raw_token);
            switch (resolved.parent.*) {
                .object => |*obj| {
                    if (!obj.orderedRemove(token)) return error.PathNotFound;
                },
                .array => |*arr| {
                    if (std.mem.eql(u8, token, "-")) return error.PathNotFound;
                    const idx = try parseArrayIndex(token);
                    if (idx >= arr.items.len) return error.PathNotFound;
                    _ = arr.orderedRemove(idx);
                },
                else => return error.TypeMismatch,
            }
            return serializeJson(allocator, root, true);
        },
        .append => {
            const val_text = value_json orelse return error.MissingValue;
            const new_val = try parseJsonValue(allocator, val_text);

            const target: *std.json.Value = blk: {
                if (std.mem.endsWith(u8, pointer, "/-")) {
                    const parent_ptr = pointer[0 .. pointer.len - 2];
                    const parent = try resolveValuePtr(allocator, &root, parent_ptr);
                    switch (parent.*) {
                        .array => break :blk parent,
                        .object => |*obj| {
                            break :blk obj.getPtr("-") orelse return error.PathNotFound;
                        },
                        else => return error.TypeMismatch,
                    }
                }
                break :blk try resolveValuePtr(allocator, &root, pointer);
            };

            switch (target.*) {
                .array => |*arr| try arr.append(new_val),
                else => return error.TypeMismatch,
            }
            return serializeJson(allocator, root, true);
        },
    }
}

test "decodePointerToken handles plain tokens and RFC 6901 escapes" {
    const alloc = std.testing.allocator;

    const plain = try decodePointerToken(alloc, "cells");
    defer alloc.free(plain);
    try std.testing.expectEqualStrings("cells", plain);

    const slash = try decodePointerToken(alloc, "a~1b");
    defer alloc.free(slash);
    try std.testing.expectEqualStrings("a/b", slash);

    const tilde = try decodePointerToken(alloc, "m~0n");
    defer alloc.free(tilde);
    try std.testing.expectEqualStrings("m~n", tilde);

    // RFC 6901: ~01 must decode to ~1, not /
    const order = try decodePointerToken(alloc, "~01");
    defer alloc.free(order);
    try std.testing.expectEqualStrings("~1", order);

    try std.testing.expectError(error.InvalidPointer, decodePointerToken(alloc, "bad~"));
    try std.testing.expectError(error.InvalidPointer, decodePointerToken(alloc, "bad~2"));
}

test "editJson get, set, delete, append" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const doc =
        \\{
        \\  "name": "microagent",
        \\  "items": [10, 20, 30],
        \\  "nested": {"flag": true}
        \\}
    ;

    // get scalar, array element, root
    try std.testing.expectEqualStrings("\"microagent\"", try editJson(arena, doc, .get, "/name", null));
    try std.testing.expectEqualStrings("20", try editJson(arena, doc, .get, "/items/1", null));
    try std.testing.expectEqualStrings("true", try editJson(arena, doc, .get, "/nested/flag", null));

    const root_out = try editJson(arena, doc, .get, "", null);
    try std.testing.expect(std.mem.indexOf(u8, root_out, "\"microagent\"") != null);

    // set existing key, new key, array element, and array append via /-
    const set_key = try editJson(arena, doc, .set, "/nested/count", "42");
    try std.testing.expect(std.mem.endsWith(u8, set_key, "\n"));
    try std.testing.expectEqualStrings("42", try editJson(arena, set_key, .get, "/nested/count", null));

    const set_elem = try editJson(arena, doc, .set, "/items/1", "99");
    try std.testing.expectEqualStrings("99", try editJson(arena, set_elem, .get, "/items/1", null));

    const set_dash = try editJson(arena, doc, .set, "/items/-", "40");
    try std.testing.expectEqualStrings("40", try editJson(arena, set_dash, .get, "/items/3", null));

    // append with both /items and /items/-
    const app1 = try editJson(arena, doc, .append, "/items", "40");
    try std.testing.expectEqualStrings("40", try editJson(arena, app1, .get, "/items/3", null));

    const app2 = try editJson(arena, doc, .append, "/items/-", "50");
    try std.testing.expectEqualStrings("50", try editJson(arena, app2, .get, "/items/3", null));

    // delete object key and array element
    const del_key = try editJson(arena, doc, .delete, "/nested/flag", null);
    try std.testing.expectError(error.PathNotFound, editJson(arena, del_key, .get, "/nested/flag", null));

    const del_elem = try editJson(arena, doc, .delete, "/items/1", null);
    try std.testing.expectEqualStrings("30", try editJson(arena, del_elem, .get, "/items/1", null));
    try std.testing.expectError(error.PathNotFound, editJson(arena, del_elem, .get, "/items/2", null));
}

test "editJson RFC 6901 ~0 and ~1 escaping" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const doc =
        \\{
        \\  "a/b": 1,
        \\  "m~n": 2,
        \\  "~1": 3,
        \\  "": 4
        \\}
    ;

    try std.testing.expectEqualStrings("1", try editJson(arena, doc, .get, "/a~1b", null));
    try std.testing.expectEqualStrings("2", try editJson(arena, doc, .get, "/m~0n", null));
    try std.testing.expectEqualStrings("3", try editJson(arena, doc, .get, "/~01", null));
    try std.testing.expectEqualStrings("4", try editJson(arena, doc, .get, "/", null));

    const updated = try editJson(arena, doc, .set, "/a~1b", "10");
    try std.testing.expectEqualStrings("10", try editJson(arena, updated, .get, "/a~1b", null));

    const deleted = try editJson(arena, updated, .delete, "/m~0n", null);
    try std.testing.expectError(error.PathNotFound, editJson(arena, deleted, .get, "/m~0n", null));
}

test "editJson Jupyter .ipynb cell editing" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const ipynb =
        \\{
        \\  "cells": [
        \\    {
        \\      "cell_type": "markdown",
        \\      "metadata": {},
        \\      "source": ["# Title\n"]
        \\    },
        \\    {
        \\      "cell_type": "code",
        \\      "execution_count": null,
        \\      "metadata": {},
        \\      "outputs": [],
        \\      "source": ["x = 1\n"]
        \\    }
        \\  ],
        \\  "metadata": {"kernelspec": {"name": "python3"}},
        \\  "nbformat": 4,
        \\  "nbformat_minor": 5
        \\}
    ;

    // Update code cell source
    const edited = try editJson(arena, ipynb, .set, "/cells/1/source", "[\"x = 2\\n\", \"print(x)\\n\"]");
    try std.testing.expectEqualStrings("\"print(x)\\n\"", try editJson(arena, edited, .get, "/cells/1/source/1", null));

    // Append a new cell using /cells/-
    const new_cell =
        \\{"cell_type":"code","execution_count":null,"metadata":{},"outputs":[],"source":["y = x + 1\n"]}
    ;
    const with_cell = try editJson(arena, edited, .append, "/cells/-", new_cell);
    try std.testing.expectEqualStrings("\"y = x + 1\\n\"", try editJson(arena, with_cell, .get, "/cells/2/source/0", null));

    // Delete first markdown cell
    const trimmed = try editJson(arena, with_cell, .delete, "/cells/0", null);
    try std.testing.expectEqualStrings("\"code\"", try editJson(arena, trimmed, .get, "/cells/0/cell_type", null));
}

test "editJson error cases" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const doc = "{\"a\": 1, \"arr\": [1, 2]}";

    try std.testing.expectError(error.InvalidPointer, editJson(arena, doc, .get, "a", null));
    try std.testing.expectError(error.InvalidPointer, editJson(arena, doc, .get, "/arr/01", null));
    try std.testing.expectError(error.InvalidPointer, editJson(arena, doc, .get, "/arr/foo", null));
    try std.testing.expectError(error.InvalidPointer, editJson(arena, doc, .delete, "", null));
    try std.testing.expectError(error.PathNotFound, editJson(arena, doc, .get, "/missing", null));
    try std.testing.expectError(error.PathNotFound, editJson(arena, doc, .get, "/arr/5", null));
    try std.testing.expectError(error.PathNotFound, editJson(arena, doc, .get, "/arr/-", null));
    try std.testing.expectError(error.PathNotFound, editJson(arena, doc, .delete, "/missing", null));
    try std.testing.expectError(error.TypeMismatch, editJson(arena, doc, .get, "/a/b", null));
    try std.testing.expectError(error.TypeMismatch, editJson(arena, doc, .append, "/a", "3"));
    try std.testing.expectError(error.InvalidJson, editJson(arena, "{bad", .get, "", null));
    try std.testing.expectError(error.InvalidJson, editJson(arena, doc, .set, "/a", "{bad"));
    try std.testing.expectError(error.MissingValue, editJson(arena, doc, .set, "/a", null));
    try std.testing.expectError(error.MissingValue, editJson(arena, doc, .append, "/arr", null));
}
