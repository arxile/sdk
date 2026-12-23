// SPDX-License-Identifier: MPL-2.0

//! What the chat formats share of a fault: how it ends an answer or stands
//! in place of one, and what the status of an HTTP answer says of a call
//! when its body says nothing that a format reads.
//!
//! A format reads a fault into a type of its own, which begins as `.{}`,
//! holds what the provider says in `message` as any value, and has a method
//! `category(Fault) ?Category`, null for a fault that says nothing the
//! format knows.

const std = @import("std");
const effects = @import("effects");

const sse = @import("sse.zig");

const Allocator = std.mem.Allocator;
const Category = effects.Category;
const Item = effects.Item;

/// The `refuse` of a format whose provider tells a fault as `Fault`: the
/// body of an answer that is no success holds one as `error`. The status
/// decides where the body does not.
pub fn Reader(comptime Fault: type) type {
    return struct {
        pub fn refuse(arena: Allocator, status: u16, body: []const u8) Item.Fault {
            const otherwise = category(status);

            const answer = sse.json(struct { @"error": Fault = .{} }, arena, body) catch
                return .{ .category = otherwise };

            return told(answer.@"error", otherwise);
        }
    };
}

/// The end of an answer that breaks on `fault`, which is one of the
/// provider unless it says otherwise.
pub fn broken(fault: anytype) Item {
    return .{ .failed = told(fault, .unavailable) };
}

fn told(fault: anytype, otherwise: Category) Item.Fault {
    return .{ .category = fault.category() orelse otherwise, .message = words(fault.message) };
}

/// What a provider says of a fault: a text, and nothing for a value of any
/// other kind. It is shown and never read, so nothing depends on its form.
fn words(message: std.json.Value) []const u8 {
    return switch (message) {
        .string => |text| text,
        else => "",
    };
}

/// The name in the `code` of a fault, where some servers write a status.
pub fn named(code: std.json.Value) ?[]const u8 {
    return switch (code) {
        .string => |name| name,
        else => null,
    };
}

/// The kind of a fault by the status in its `code`, where others write a
/// name.
pub fn coded(code: std.json.Value) ?Category {
    return switch (code) {
        .integer => |status| category(std.math.cast(u16, status) orelse 0),
        else => null,
    };
}

/// The kind of the fault behind an answer that is no success.
fn category(status: u16) Category {
    return switch (status) {
        // A payment that is due withholds the account as a wrong key does.
        401, 402, 403 => .auth,
        408 => .unavailable,
        429 => .rate_limited,
        400, 404...407, 409...428, 430...499 => .invalid_request,
        500...599 => .unavailable,
        // An answer that is neither a success nor an error is none that a
        // call expects: a redirect, which the transport does not follow.
        else => .invalid_response,
    };
}

const testing = std.testing;

test "a fault is told by its body, or else by its status, and carries the words of the provider alone" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const Told = struct {
        refused: bool = false,
        message: std.json.Value = .null,

        pub fn category(fault: @This()) ?Category {
            return if (fault.refused) .refused else null;
        }
    };

    const cases = [_]struct { u16, []const u8, Item.Fault }{
        .{ 429, "{\"error\":{\"refused\":true,\"message\":\"No.\",\"account\":\"a_1\"},\"user_id\":\"user_1\"}", .{ .category = .refused, .message = "No." } },
        .{ 429, "{\"error\":{\"message\":\"Slow down.\"}}", .{ .category = .rate_limited, .message = "Slow down." } },
        // Words that are no text say nothing, and neither does a body that
        // is no fault.
        .{ 429, "{\"error\":{\"message\":{\"text\":\"Slow down.\"}}}", .rate_limited },
        .{ 401, "{\"error\":\"no\"}", .auth },
        .{ 401, "{}", .auth },
        .{ 502, "<html>Bad gateway</html>", .unavailable },
        .{ 502, "", .unavailable },
    };

    for (cases) |case| {
        const status, const body, const expected = case;

        try testing.expectEqualDeep(expected, Reader(Told).refuse(arena.allocator(), status, body));
    }

    // In the middle of an answer nothing but the fault tells its kind.
    try testing.expectEqualDeep(Item{ .failed = .{ .category = .unavailable, .message = "No." } }, broken(Told{ .message = .{ .string = "No." } }));
    try testing.expectEqualDeep(Item{ .failed = .refused }, broken(Told{ .refused = true }));
}

test "a code is a name or a status, and one that is out of range is none that a call expects" {
    try testing.expectEqualStrings("slow_down", named(.{ .string = "slow_down" }).?);
    try testing.expectEqual(null, coded(.{ .string = "slow_down" }));

    try testing.expectEqual(null, named(.{ .integer = 429 }));
    try testing.expectEqual(.rate_limited, coded(.{ .integer = 429 }).?);
    try testing.expectEqual(.invalid_response, coded(.{ .integer = -1 }).?);

    try testing.expectEqual(null, named(.null));
    try testing.expectEqual(null, coded(.null));
}

test "a status tells the kind of a fault" {
    const cases = [_]struct { u16, effects.Category }{
        .{ 400, .invalid_request },
        .{ 401, .auth },
        .{ 402, .auth },
        .{ 403, .auth },
        .{ 404, .invalid_request },
        .{ 408, .unavailable },
        .{ 413, .invalid_request },
        .{ 429, .rate_limited },
        .{ 499, .invalid_request },
        .{ 500, .unavailable },
        .{ 529, .unavailable },
        .{ 599, .unavailable },
        .{ 302, .invalid_response },
        .{ 199, .invalid_response },
        .{ 600, .invalid_response },
        .{ 0, .invalid_response },
    };

    for (cases) |case| {
        const status, const expected = case;

        try testing.expectEqual(expected, category(status));
    }
}
