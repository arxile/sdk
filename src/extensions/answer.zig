// SPDX-License-Identifier: MPL-2.0

//! What the chat formats share of an answer: the parts that its text opens,
//! and the count of tokens it tells.

const std = @import("std");
const effects = @import("effects");

const Allocator = std.mem.Allocator;

/// The parts an answer has opened so far. A provider tells a thought from
/// a reply and knows nothing of parts, so text of the other kind opens the
/// next part, and consecutive pieces of one kind are one part.
pub const Parts = struct {
    count: u32 = 0,
    /// What the last part holds; null while there is none.
    last: ?Kind = null,

    /// What the text of an answer is. A thought becomes a hidden part.
    pub const Kind = enum { reply, thought };

    /// Adds `text` to the part of its kind. A text of nothing adds no
    /// item, since a delta never carries one.
    pub fn add(
        parts: *Parts,
        arena: Allocator,
        items: *std.ArrayList(effects.Item),
        kind: Kind,
        text: []const u8,
    ) effects.format.DecodeError!void {
        if (text.len == 0) return;

        const hidden = switch (kind) {
            .reply => false,
            .thought => true,
        };

        if (parts.last != kind) {
            parts.count = std.math.add(u32, parts.count, 1) catch return error.Malformed;
            parts.last = kind;
        }

        try items.append(arena, .{ .delta = .{ .part = parts.count - 1, .hidden = hidden, .text = text } });
    }
};

/// The tokens that the member `name` of `usage` tells, or null when it
/// tells none. A count is a whole number above zero, however a server
/// writes it: as `125`, as `125.0`, or wider than the parser reads a
/// number. Zero is what a server says that does not count, or not yet.
/// Anything else is no count and no fault: the core estimates what no
/// provider tells, and an answer is not lost to its accounting.
pub fn count(usage: std.json.Value, name: []const u8) ?u64 {
    const members = switch (usage) {
        .object => |members| members,
        else => return null,
    };

    const tokens: ?u64 = switch (members.get(name) orelse return null) {
        .integer => |tokens| std.math.cast(u64, tokens),
        .float => |tokens| if (tokens >= 0 and tokens < 0x1p64 and @round(tokens) == tokens) @trunc(tokens) else null,
        .number_string => |digits| std.fmt.parseInt(u64, digits, 10) catch null,
        else => null,
    };

    return if (tokens == 0) null else tokens;
}

const testing = std.testing;

test "a count is a whole number above zero, and anything else is none" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const usage = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(),
        \\{"whole":125,"pointed":125.0,"powered":1e2,"large":18446744073709551615,
        \\ "none":0,"nought":0.0,"below":-1,"under":-1.0,"broken":12.5,"wide":1e30,"over":18446744073709551616,
        \\ "text":"125","absent":null,"nested":{"whole":1}}
    , .{});

    try testing.expectEqual(125, count(usage, "whole"));
    try testing.expectEqual(125, count(usage, "pointed"));
    try testing.expectEqual(100, count(usage, "powered"));
    try testing.expectEqual(std.math.maxInt(u64), count(usage, "large"));

    for ([_][]const u8{ "none", "nought", "below", "under", "broken", "wide", "over", "text", "absent", "nested", "missing" }) |name| {
        try testing.expectEqual(null, count(usage, name));
    }

    for ([_]std.json.Value{ .null, .{ .integer = 125 }, .{ .string = "whole" }, .{ .bool = true } }) |other| {
        try testing.expectEqual(null, count(other, "whole"));
    }
}

test "text of one kind is one part, and text of the other kind opens the next" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var parts: Parts = .{};
    var items: std.ArrayList(effects.Item) = .empty;

    for ([_]struct { Parts.Kind, []const u8 }{
        .{ .thought, "" }, .{ .thought, "a" }, .{ .thought, "b" }, .{ .reply, "c" }, .{ .thought, "" }, .{ .reply, "d" }, .{ .thought, "e" },
    }) |piece| {
        const kind, const text = piece;

        try parts.add(arena.allocator(), &items, kind, text);
    }

    const expected: []const effects.Item = &.{
        .{ .delta = .{ .part = 0, .hidden = true, .text = "a" } },
        .{ .delta = .{ .part = 0, .hidden = true, .text = "b" } },
        .{ .delta = .{ .part = 1, .hidden = false, .text = "c" } },
        .{ .delta = .{ .part = 1, .hidden = false, .text = "d" } },
        .{ .delta = .{ .part = 2, .hidden = true, .text = "e" } },
    };

    try testing.expectEqualDeep(expected, items.items);

    var full: Parts = .{ .count = std.math.maxInt(u32), .last = .thought };

    try testing.expectError(error.Malformed, full.add(arena.allocator(), &items, .reply, "f"));
}
