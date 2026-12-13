//! Opt-in interactive user clarification tool.
//!
//! Formats concise numbered prompts, resolves 1-based numeric choice selections
//! or free-form text replies, and reads a single bounded line from `/dev/tty`
//! (falling back to stderr/stdin) when running in an interactive session.

const std = @import("std");
const Io = std.Io;

pub const max_question_bytes: usize = 4096;
pub const max_choices: usize = 16;
pub const max_answer_bytes: usize = 4096;

pub const non_interactive_error_msg = "error: ask_user requires an interactive session (TTY / --repl)";

/// Formats a concise numbered prompt:
/// `"? <question>\n  1) <choice1>\n  2) <choice2>\n> "`
/// When `choices` is empty, omits the numbered list:
/// `"? <question>\n> "`
pub fn formatPrompt(
    allocator: std.mem.Allocator,
    question: []const u8,
    choices: []const []const u8,
) ![]u8 {
    const q = question[0..@min(question.len, max_question_bytes)];
    const capped_choices = choices[0..@min(choices.len, max_choices)];

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, "? ");
    try out.appendSlice(allocator, q);
    try out.append(allocator, '\n');

    var num_buf: [24]u8 = undefined;
    for (capped_choices, 0..) |choice, idx| {
        const prefix = std.fmt.bufPrint(&num_buf, "  {d}) ", .{idx + 1}) catch unreachable;
        try out.appendSlice(allocator, prefix);
        try out.appendSlice(allocator, choice);
        try out.append(allocator, '\n');
    }

    try out.appendSlice(allocator, "> ");
    return out.toOwnedSlice(allocator);
}

/// Trims leading/trailing whitespace and CR/LF from `raw_line`.
/// If `choices` is non-empty and the trimmed text is a 1-based integer index in
/// `1..choices.len`, returns `choices[idx - 1]`; otherwise returns the trimmed
/// free-form text.
pub fn resolveAnswer(raw_line: []const u8, choices: []const []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, raw_line, " \t\r\n");
    if (choices.len > 0 and trimmed.len > 0 and trimmed[0] >= '0' and trimmed[0] <= '9') {
        if (std.fmt.parseInt(usize, trimmed, 10)) |idx| {
            if (idx >= 1 and idx <= choices.len) {
                return choices[idx - 1];
            }
        } else |_| {}
    }
    return trimmed;
}

fn readBoundedLine(reader: *Io.Reader, buf: []u8) ![]const u8 {
    var len: usize = 0;
    while (len < buf.len) {
        var byte_buf: [1]u8 = undefined;
        const n = reader.readSliceShort(&byte_buf) catch return error.ReadFailed;
        if (n == 0) break;
        const c = byte_buf[0];
        if (c == '\n') break;
        buf[len] = c;
        len += 1;
    }
    return buf[0..len];
}

/// Prompts the user interactively and returns their resolved answer.
/// Returns `error.NonInteractive` if `interactive` is `false`.
pub noinline fn askInteractive(
    io: std.Io,
    allocator: std.mem.Allocator,
    question: []const u8,
    choices: []const []const u8,
    interactive: bool,
) ![]u8 {
    @branchHint(.cold);

    if (!interactive) return error.NonInteractive;

    const capped_choices = choices[0..@min(choices.len, max_choices)];
    const prompt = try formatPrompt(allocator, question, capped_choices);
    defer allocator.free(prompt);

    var line_buf: [max_answer_bytes]u8 = undefined;
    var read_buf: [256]u8 = undefined;

    const raw_line = if (Io.Dir.cwd().openFile(io, "/dev/tty", .{ .mode = .read_write })) |tty_file| blk: {
        var tty = tty_file;
        defer tty.close(io);
        try tty.writeStreamingAll(io, prompt);
        var reader = tty.readerStreaming(io, &read_buf);
        break :blk try readBoundedLine(&reader.interface, &line_buf);
    } else |_| blk: {
        try Io.File.stderr().writeStreamingAll(io, prompt);
        var reader = Io.File.stdin().readerStreaming(io, &read_buf);
        break :blk try readBoundedLine(&reader.interface, &line_buf);
    };

    const resolved = resolveAnswer(raw_line, capped_choices);
    return allocator.dupe(u8, resolved);
}

// ============================================================================
// Tests
// ============================================================================

test "formatPrompt: with choices and without choices" {
    const alloc = std.testing.allocator;

    const no_choices = try formatPrompt(alloc, "Which target?", &.{});
    defer alloc.free(no_choices);
    try std.testing.expectEqualStrings("? Which target?\n> ", no_choices);

    const choices = [_][]const u8{ "Debug", "ReleaseSafe", "ReleaseSmall" };
    const with_choices = try formatPrompt(alloc, "Build mode?", &choices);
    defer alloc.free(with_choices);
    try std.testing.expectEqualStrings(
        "? Build mode?\n  1) Debug\n  2) ReleaseSafe\n  3) ReleaseSmall\n> ",
        with_choices,
    );
}

test "formatPrompt: caps choices at max_choices" {
    const alloc = std.testing.allocator;

    var many: [max_choices + 4][]const u8 = undefined;
    for (&many) |*slot| slot.* = "opt";

    const prompt = try formatPrompt(alloc, "Pick one", &many);
    defer alloc.free(prompt);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "  16) opt\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "  17) opt\n") == null);
}

test "resolveAnswer: numeric choice, out-of-range fallback, free text, and whitespace/CRLF" {
    const choices = [_][]const u8{ "Postgres", "SQLite", "MySQL" };

    // Valid 1-based selections
    try std.testing.expectEqualStrings("Postgres", resolveAnswer("1", &choices));
    try std.testing.expectEqualStrings("SQLite", resolveAnswer("  2\r\n", &choices));
    try std.testing.expectEqualStrings("MySQL", resolveAnswer("\t3 \n", &choices));

    // Out-of-range numeric falls back to trimmed free-form text
    try std.testing.expectEqualStrings("0", resolveAnswer("0\n", &choices));
    try std.testing.expectEqualStrings("4", resolveAnswer("4\r\n", &choices));
    try std.testing.expectEqualStrings("-1", resolveAnswer("-1", &choices));
    try std.testing.expectEqualStrings("+1", resolveAnswer("+1", &choices));

    // Free-form text with choices present
    try std.testing.expectEqualStrings("DuckDB", resolveAnswer("  DuckDB \r\n", &choices));

    // Empty / whitespace-only reply
    try std.testing.expectEqualStrings("", resolveAnswer("   \t\r\n", &choices));

    // No choices: numeric input stays literal trimmed text
    try std.testing.expectEqualStrings("1", resolveAnswer(" 1\r\n", &.{}));
    try std.testing.expectEqualStrings("custom answer", resolveAnswer("custom answer\n", &.{}));
}

test "askInteractive: refuses non-interactive sessions" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    const choices = [_][]const u8{ "Yes", "No" };

    try std.testing.expectError(
        error.NonInteractive,
        askInteractive(io, alloc, "Proceed?", &choices, false),
    );
}
