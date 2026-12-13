//! Ultra-compact, zero-allocation structured scratchpad validation tool.

const std = @import("std");

/// Maximum allowed length of a scratchpad thought in bytes (32 KiB).
pub const max_thought_bytes: usize = 32 * 1024;

/// Validation errors returned by `validateThought`.
pub const Error = error{
    EmptyThought,
    ThoughtTooLong,
    InvalidUtf8,
};

/// Validates that `thought` is non-empty, within `max_thought_bytes`, and
/// valid UTF-8. Returns `"ok"` on success without allocating.
pub fn validateThought(thought: []const u8) Error![]const u8 {
    if (std.mem.trim(u8, thought, " \t\r\n").len == 0) {
        return error.EmptyThought;
    }
    if (thought.len > max_thought_bytes) {
        return error.ThoughtTooLong;
    }
    if (!std.unicode.utf8ValidateSlice(thought)) {
        return error.InvalidUtf8;
    }
    return "ok";
}

// ============================================================================
// Tests
// ============================================================================

test "validateThought accepts valid thoughts up to max_thought_bytes" {
    try std.testing.expectEqualStrings("ok", try validateThought("Plan step 1: inspect outline.zig"));
    try std.testing.expectEqualStrings("ok", try validateThought("UTF-8 check: αβγ 🚀"));

    var max_buf: [max_thought_bytes]u8 = undefined;
    @memset(&max_buf, 'a');
    try std.testing.expectEqualStrings("ok", try validateThought(&max_buf));
}

test "validateThought rejects empty and whitespace-only thoughts" {
    try std.testing.expectError(error.EmptyThought, validateThought(""));
    try std.testing.expectError(error.EmptyThought, validateThought("   \t\r\n  "));
}

test "validateThought rejects oversized thoughts" {
    var too_big: [max_thought_bytes + 1]u8 = undefined;
    @memset(&too_big, 'x');
    try std.testing.expectError(error.ThoughtTooLong, validateThought(&too_big));
}

test "validateThought rejects invalid UTF-8" {
    const bad_utf8 = [_]u8{ 'o', 'k', ' ', 0xFF, 0xFE };
    try std.testing.expectError(error.InvalidUtf8, validateThought(&bad_utf8));
}
