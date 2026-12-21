// SPDX-License-Identifier: MPL-2.0

//! What the chat formats share: how the turns of a transcript become the
//! messages of a chat, and what a call carries of each.

const std = @import("std");
const effects = @import("effects");

const Allocator = std.mem.Allocator;
const Generate = effects.Request.Generate;
const Turn = effects.Request.Turn;

/// Whose a message is, as the provider of the speaker sees it.
pub const Role = enum { speaker, other };

pub const Message = struct {
    role: Role,
    /// The texts of its parts, none of them empty.
    texts: []const []const u8,
};

/// What closes a request that would end with a reply of the speaker, for
/// an endpoint that continues no reply it is given.
pub const closing = "Continue your last message from where it stopped.";

pub fn role(speaker: effects.ParticipantId, turn: Turn) Role {
    return if (turn.author.eql(speaker)) .speaker else .other;
}

/// The text of a part as a call carries it, or null when the call carries
/// nothing of the part. A hidden part of the speaker's own turn is a
/// thought, which returns to a provider as an attachment and never as
/// text. A text of nothing says nothing, and a provider may refuse it.
fn carried(of: Role, part: effects.Part) ?[]const u8 {
    if (of == .speaker and part.visibility == .only) return null;

    return switch (part.content) {
        .text => |text| if (text.len == 0) null else text,
    };
}

/// The bytes of text that a call by `speaker` carries of a turn.
pub fn textLen(speaker: effects.ParticipantId, turn: Turn) usize {
    const of = role(speaker, turn);

    var len: usize = 0;

    for (turn.parts) |part| {
        if (carried(of, part)) |text| len += text.len;
    }

    return len;
}

/// The tokens of `len` bytes of text at `token_len` bytes to a token, and
/// more than any window holds for a text too long to count.
pub fn estimate(len: usize, token_len: usize) u32 {
    const tokens = len / token_len + @intFromBool(len % token_len != 0);

    return std.math.cast(u32, tokens) orelse std.math.maxInt(u32);
}

/// The messages of a request. Consecutive turns of one role form one
/// message, and a turn of which the call carries nothing forms none. A
/// request that would end with a reply of the speaker is closed with a
/// message of its own, unless the endpoint continues a reply: `prefill`.
/// The result lives in `arena`.
pub fn messages(arena: Allocator, prefill: bool, request: Generate) Allocator.Error![]const Message {
    var list: std.ArrayList(Message) = .empty;
    var texts: std.ArrayList([]const u8) = .empty;
    var current: ?Role = null;

    for (request.transcript) |turn| {
        const of = role(request.speaker, turn);

        for (turn.parts) |part| {
            const text = carried(of, part) orelse continue;

            if (current) |before| {
                if (before != of) try list.append(arena, .{ .role = before, .texts = try texts.toOwnedSlice(arena) });
            }

            current = of;

            try texts.append(arena, text);
        }
    }

    const last = current orelse return &.{};

    try list.append(arena, .{ .role = last, .texts = try texts.toOwnedSlice(arena) });

    if (last == .speaker and !prefill) try list.append(arena, .{ .role = .other, .texts = &.{closing} });

    return list.items;
}

const testing = std.testing;

const ann: effects.ParticipantId = .{ .bytes = @splat(0xa1) };
const bo: effects.ParticipantId = .{ .bytes = @splat(0xb0) };
const cy: effects.ParticipantId = .{ .bytes = @splat(0xc7) };

fn said(author: effects.ParticipantId, comptime text: []const u8) Turn {
    return .{ .author = author, .name = "", .parts = &.{.{ .visibility = .all, .content = .{ .text = text } }} };
}

/// A turn of Bo that begins with a thought.
const thoughtful: Turn = .{ .author = bo, .name = "Bo", .parts = &.{
    .{ .visibility = .{ .only = &.{bo} }, .content = .{ .text = "She is early." } },
    .{ .visibility = .all, .content = .{ .text = "Good morning." } },
} };

/// A turn of Ann that whispers to Bo.
const whispered: Turn = .{ .author = ann, .name = "Ann", .parts = &.{
    .{ .visibility = .{ .only = &.{bo} }, .content = .{ .text = "Not a word to Cy." } },
} };

fn asked(speaker: effects.ParticipantId, turns: []const Turn) Generate {
    return .{ .generation = .{ .bytes = @splat(0x9e) }, .speaker = speaker, .reply = 512, .transcript = turns };
}

test "consecutive turns of one role form one message" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const made = try messages(arena.allocator(), false, asked(bo, &.{
        said(ann, "Hello."),
        said(cy, "Hi, Ann."),
        said(bo, "Good "),
        said(bo, "morning."),
        said(ann, "You are early."),
    }));

    try testing.expectEqual(@as(usize, 3), made.len);
    try testing.expectEqual(Role.other, made[0].role);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "Hello.", "Hi, Ann." }), made[0].texts);
    try testing.expectEqual(Role.speaker, made[1].role);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "Good ", "morning." }), made[1].texts);
    try testing.expectEqual(Role.other, made[2].role);
    try testing.expectEqualDeep(@as([]const []const u8, &.{"You are early."}), made[2].texts);
}

test "a call carries no thought of its speaker, and what was hidden for the speaker by another" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const made = try messages(arena.allocator(), false, asked(bo, &.{ thoughtful, whispered }));

    try testing.expectEqual(@as(usize, 2), made.len);
    try testing.expectEqualDeep(@as([]const []const u8, &.{"Good morning."}), made[0].texts);
    try testing.expectEqualDeep(@as([]const []const u8, &.{"Not a word to Cy."}), made[1].texts);

    try testing.expectEqual(@as(usize, 13), textLen(bo, thoughtful));
    try testing.expectEqual(@as(usize, 17), textLen(bo, whispered));
}

test "a turn of which a call carries nothing forms no message" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const silent: Turn = .{ .author = bo, .name = "Bo", .parts = thoughtful.parts[0..1] };

    const made = try messages(arena.allocator(), false, asked(bo, &.{
        said(ann, "Hello."),
        silent,
        said(ann, ""),
        said(ann, "Bo?"),
    }));

    try testing.expectEqual(@as(usize, 1), made.len);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "Hello.", "Bo?" }), made[0].texts);
    try testing.expectEqual(@as(usize, 0), textLen(bo, silent));
    try testing.expectEqual(@as(usize, 0), (try messages(arena.allocator(), false, asked(bo, &.{silent}))).len);
    try testing.expectEqual(@as(usize, 0), (try messages(arena.allocator(), false, asked(bo, &.{}))).len);
}

test "a request that ends with a reply of the speaker is closed, unless the endpoint continues a reply" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const turns = [_]Turn{ said(ann, "Hello."), said(bo, "Good mor") };
    const closed = try messages(arena.allocator(), false, asked(bo, &turns));
    const open = try messages(arena.allocator(), true, asked(bo, &turns));

    try testing.expectEqual(@as(usize, 3), closed.len);
    try testing.expectEqual(Role.other, closed[2].role);
    try testing.expectEqualDeep(@as([]const []const u8, &.{closing}), closed[2].texts);
    try testing.expectEqual(@as(usize, 2), open.len);
    try testing.expectEqual(Role.speaker, open[1].role);

    // To another speaker the same reply is a turn of someone else.
    try testing.expectEqual(@as(usize, 1), (try messages(arena.allocator(), false, asked(cy, &turns))).len);
}

test "an estimate rounds up, and a text too long to count takes more than any window" {
    try testing.expectEqual(@as(u32, 0), estimate(0, 3));
    try testing.expectEqual(@as(u32, 1), estimate(1, 3));
    try testing.expectEqual(@as(u32, 1), estimate(3, 3));
    try testing.expectEqual(@as(u32, 2), estimate(4, 3));
    try testing.expectEqual(@as(u32, std.math.maxInt(u32)), estimate(std.math.maxInt(usize), 1));
}
