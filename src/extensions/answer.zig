// SPDX-License-Identifier: MPL-2.0

//! What the chat formats share of an answer: the parts that its text opens,
//! and the count of tokens it tells.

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

/// The tokens that the member `name` of `usage` tells, or null when it
/// tells none. A count is a whole number that is not negative, however a
/// server writes it: as `125`, as `125.0`, or wider than the parser reads
/// a number. Anything else is no count and no fault: the core estimates
/// what no provider tells, and an answer is not lost to its accounting.
pub fn count(usage: std.json.Value, name: []const u8) ?u64 {
    const members = switch (usage) {
        .object => |members| members,
        else => return null,
    };

    return switch (members.get(name) orelse return null) {
        .integer => |tokens| std.math.cast(u64, tokens),
        .float => |tokens| if (tokens >= 0 and tokens < 0x1p64 and @round(tokens) == tokens) @intFromFloat(tokens) else null,
        .number_string => |digits| std.fmt.parseInt(u64, digits, 10) catch null,
        else => null,
    };
}

/// What a provider says of a fault, as its `message` holds it: a text, and
/// nothing for a value of any other kind. The text is shown and never
/// read, so nothing depends on its form.
pub fn words(message: std.json.Value) []const u8 {
    return switch (message) {
        .string => |text| text,
        else => "",
    };
}

const testing = std.testing;

test "the words of a fault are a text, and a value of another kind says nothing" {
    try testing.expectEqualStrings("Slow down.", words(.{ .string = "Slow down." }));
    try testing.expectEqualStrings("", words(.null));
    try testing.expectEqualStrings("", words(.{ .integer = 429 }));
}

test "a count is a whole number that is not negative, and anything else is none" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const usage = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(),
        \\{"whole":125,"none":0,"pointed":125.0,"powered":1e2,"large":18446744073709551615,
        \\ "below":-1,"under":-1.0,"broken":12.5,"wide":1e30,"over":18446744073709551616,
        \\ "text":"125","absent":null,"nested":{"whole":1}}
    , .{});

    try testing.expectEqual(@as(?u64, 125), count(usage, "whole"));
    try testing.expectEqual(@as(?u64, 0), count(usage, "none"));
    try testing.expectEqual(@as(?u64, 125), count(usage, "pointed"));
    try testing.expectEqual(@as(?u64, 100), count(usage, "powered"));
    try testing.expectEqual(@as(?u64, std.math.maxInt(u64)), count(usage, "large"));

    for ([_][]const u8{ "below", "under", "broken", "wide", "over", "text", "absent", "nested", "missing" }) |name| {
        try testing.expectEqual(null, count(usage, name));
    }

    for ([_]std.json.Value{ .null, .{ .integer = 125 }, .{ .string = "whole" }, .{ .bool = true } }) |other| {
        try testing.expectEqual(null, count(other, "whole"));
    }
}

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
