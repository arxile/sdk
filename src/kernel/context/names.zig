// SPDX-License-Identifier: MPL-2.0

//! What the participants of a session are called in a text.

const std = @import("std");
const protocol = @import("protocol");

const Names = @import("macro.zig").Names;

const Allocator = std.mem.Allocator;
const Participant = protocol.model.Participant;
const ParticipantId = protocol.id.ParticipantId;

/// What parts the names of several.
const separator = ", ";

/// The name that a card gives its character in the place of its own.
pub const Nickname = struct {
    participant: ParticipantId,
    name: []const u8,
};

/// The names in a text of `author`, who is among `participants`. It speaks
/// for itself, and to those of the other kind; where a session has none of
/// them, to everyone else.
pub fn of(
    arena: Allocator,
    participants: []const Participant,
    nicknames: []const Nickname,
    author: ParticipantId,
) Allocator.Error!Names {
    const self = for (participants) |participant| {
        if (participant.id.eql(author)) break participant;
    } else unreachable;

    var humans: std.ArrayList([]const u8) = .empty;
    var characters: std.ArrayList([]const u8) = .empty;
    var others: std.ArrayList([]const u8) = .empty;

    for (participants) |participant| {
        const name = called(participant, nicknames);

        try switch (participant.kind) {
            .human => humans.append(arena, name),
            .character => characters.append(arena, name),
        };

        if (!participant.id.eql(author)) try others.append(arena, name);
    }

    const everyone = try std.mem.join(arena, separator, others.items);
    const group = try std.mem.join(arena, separator, characters.items);
    const own = called(self, nicknames);

    return .{
        .char = if (self.kind == .character) own else if (characters.items.len == 0) everyone else group,
        .user = if (self.kind == .human) own else if (humans.items.len == 0) everyone else try std.mem.join(arena, separator, humans.items),
        .group = group,
        .others = everyone,
    };
}

fn called(participant: Participant, nicknames: []const Nickname) []const u8 {
    for (nicknames) |nickname| {
        if (nickname.participant.eql(participant.id)) return nickname.name;
    }

    return participant.name;
}

const testing = std.testing;

fn member(comptime byte: u8, kind: Participant.Kind, name: []const u8) Participant {
    return .{ .id = .{ .bytes = @splat(byte) }, .kind = kind, .name = name };
}

test "an author speaks for itself and to those of the other kind, or to everyone else" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const ann = member(1, .human, "Ann");
    const dan = member(2, .human, "Dan");
    const bo = member(3, .character, "Robert");
    const cy = member(4, .character, "Cy");
    const nicknames = [_]Nickname{.{ .participant = bo.id, .name = "Bo" }};

    const cases = [_]struct { []const Participant, Participant, Names }{
        .{ &.{ ann, bo }, bo, .{ .char = "Bo", .user = "Ann", .group = "Bo", .others = "Ann" } },
        .{ &.{ ann, bo }, ann, .{ .char = "Bo", .user = "Ann", .group = "Bo", .others = "Bo" } },
        .{ &.{ ann, bo, cy, dan }, bo, .{ .char = "Bo", .user = "Ann, Dan", .group = "Bo, Cy", .others = "Ann, Cy, Dan" } },
        .{ &.{ ann, bo, cy, dan }, dan, .{ .char = "Bo, Cy", .user = "Dan", .group = "Bo, Cy", .others = "Ann, Bo, Cy" } },
        .{ &.{ bo, cy }, cy, .{ .char = "Cy", .user = "Bo", .group = "Bo, Cy", .others = "Bo" } },
        .{ &.{ ann, dan }, ann, .{ .char = "Dan", .user = "Ann", .group = "", .others = "Dan" } },
        .{ &.{bo}, bo, .{ .char = "Bo", .user = "", .group = "Bo", .others = "" } },
    };

    for (cases, 0..) |case, number| {
        errdefer std.debug.print("case {d}\n", .{number});

        const participants, const author, const expected = case;

        try testing.expectEqualDeep(expected, try of(arena.allocator(), participants, &nicknames, author.id));
    }
}
