// SPDX-License-Identifier: MPL-2.0

//! What the chat formats share of an answer: the parts that its text opens.

const std = @import("std");
const effects = @import("effects");

/// The parts an answer has opened so far. A provider tells a thought from
/// a reply and knows nothing of parts, so text of the other kind opens the
/// next part, and consecutive pieces of one kind are one part.
pub const Parts = struct {
    count: u32 = 0,
    /// Whether the last part is hidden; it says nothing while there is none.
    hidden: bool = false,

    /// The delta that adds `text` to the part of its kind, or null for a
    /// text of nothing, which a delta never carries.
    pub fn add(parts: *Parts, hidden: bool, text: []const u8) error{Malformed}!?effects.Item {
        if (text.len == 0) return null;

        if (parts.count == 0 or parts.hidden != hidden) {
            parts.count = std.math.add(u32, parts.count, 1) catch return error.Malformed;
            parts.hidden = hidden;
        }

        return .{ .delta = .{ .part = parts.count - 1, .hidden = hidden, .text = text } };
    }
};

const testing = std.testing;

test "text of one kind is one part, and text of the other kind opens the next" {
    var parts: Parts = .{};

    try testing.expectEqual(null, try parts.add(true, ""));
    try testing.expectEqualDeep(effects.Item{ .delta = .{ .part = 0, .hidden = true, .text = "a" } }, (try parts.add(true, "a")).?);
    try testing.expectEqualDeep(effects.Item{ .delta = .{ .part = 0, .hidden = true, .text = "b" } }, (try parts.add(true, "b")).?);
    try testing.expectEqualDeep(effects.Item{ .delta = .{ .part = 1, .hidden = false, .text = "c" } }, (try parts.add(false, "c")).?);
    try testing.expectEqual(null, try parts.add(true, ""));
    try testing.expectEqualDeep(effects.Item{ .delta = .{ .part = 1, .hidden = false, .text = "d" } }, (try parts.add(false, "d")).?);
    try testing.expectEqualDeep(effects.Item{ .delta = .{ .part = 2, .hidden = true, .text = "e" } }, (try parts.add(true, "e")).?);

    var full: Parts = .{ .count = std.math.maxInt(u32), .hidden = true };

    try testing.expectError(error.Malformed, full.add(false, "f"));
}
