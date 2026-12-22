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
    /// The texts of its parts, none of them blank.
    texts: []const []const u8,
};

/// What a request of no message opens with, since a provider refuses a
/// request that holds none. It stands where the first message of a
/// scenario will.
pub const opening = "Begin the conversation.";

/// What closes a request that would end with a reply of the speaker, for
/// an endpoint that continues no reply it is given: after a reply that was
/// cut short, and after one that came to its end.
pub const continuing = "Continue your last message from where it stopped.";
pub const closing = "Write your next message.";

pub fn role(speaker: effects.ParticipantId, turn: Turn) Role {
    return if (turn.author.eql(speaker)) .speaker else .other;
}

/// Whether a part is a thought of the speaker: a part of its own turn that
/// it alone sees. What the speaker hid for some and not for all is no
/// thought, and neither is what another hid for the speaker.
fn thought(speaker: effects.ParticipantId, turn: Turn, part: effects.Part) bool {
    if (!turn.author.eql(speaker)) return false;

    return switch (part.visibility) {
        .all => false,
        .only => |seeing| seeing.len == 1 and seeing[0].eql(speaker),
    };
}

/// The text of a part as a call carries it, or null when the call carries
/// nothing of the part. A thought returns to a provider as an attachment
/// and never as text. A text of nothing says nothing, and a provider may
/// refuse it.
fn carried(speaker: effects.ParticipantId, turn: Turn, part: effects.Part) ?[]const u8 {
    if (thought(speaker, turn, part)) return null;

    return switch (part.content) {
        .text => |text| if (text.len == 0) null else text,
    };
}

/// Whether a character is whitespace, by the set that the Messages API was
/// seen to count as such.
fn white(codepoint: u21) bool {
    return switch (codepoint) {
        0x09...0x0d, 0x1c...0x20, 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => true,
        else => false,
    };
}

/// A text without the whitespace at its end. Bytes that are no text are
/// not judged.
fn trimmed(text: []const u8) []const u8 {
    const view = std.unicode.Utf8View.init(text) catch return text;

    var codepoints = view.iterator();
    var end: usize = 0;

    while (codepoints.nextCodepoint()) |codepoint| {
        if (!white(codepoint)) end = codepoints.i;
    }

    return text[0..end];
}

/// Whether a text is of whitespace alone. A provider refuses a message
/// that holds no other text. It stops at the first character that is
/// none, since every turn of a history is asked with every count.
fn blank(text: []const u8) bool {
    var rest = text;

    while (rest.len != 0) {
        const len = std.unicode.utf8ByteSequenceLength(rest[0]) catch return false;

        if (len > rest.len) return false;

        const codepoint: u21 = switch (len) {
            1 => rest[0],
            2 => std.unicode.utf8Decode2(rest[0..2].*) catch return false,
            3 => std.unicode.utf8Decode3(rest[0..3].*) catch return false,
            // No whitespace takes four bytes.
            else => return false,
        };

        if (!white(codepoint)) return false;

        rest = rest[len..];
    }

    return true;
}

/// The bytes of text that a call by `speaker` carries of a turn.
fn textLen(speaker: effects.ParticipantId, turn: Turn) usize {
    var len: usize = 0;

    for (turn.parts) |part| {
        if (carried(speaker, turn, part)) |text| len += text.len;
    }

    return len;
}

/// Whether a call by `speaker` carries a text of a turn that is not blank,
/// so that the turn forms a message or joins one.
fn speaks(speaker: effects.ParticipantId, turn: Turn) bool {
    for (turn.parts) |part| {
        const text = carried(speaker, turn, part) orelse continue;

        if (!blank(text)) return true;
    }

    return false;
}

/// The bytes of text that a number of tokens stands for. The providers
/// count with tokenizers of their own, so a count is an estimate, and a
/// format sets its rate below what plain English takes at its provider: a
/// count under what the provider takes cuts a history too late.
pub const Rate = struct {
    bytes: usize,
    tokens: usize,
};

/// Three bytes to a token, below the 3.8 and more that the tokenizers of
/// most providers were seen to take; a script of three bytes to a
/// character can still take more.
const common: Rate = .{ .bytes = 3, .tokens = 1 };

/// The tokens a message takes beside its text.
const message_cost = 4;

const Common = Measured(common);

/// The measure of a chat format that counts at the common rate.
pub const measure = Common.measure;

/// The measure of a chat format whose provider takes `rate`.
pub fn Measured(comptime rate: Rate) type {
    return struct {
        /// What the format adds to a request is the turn that `messages`
        /// adds: one at most, the opening one or either of the two that
        /// close.
        pub const measure: effects.format.Measure = .{
            .turn = cost,
            .added = .{ .tokens = estimate(@max(opening.len, continuing.len, closing.len)) + message_cost, .exact = false },
        };

        /// What a turn takes of a context window as a call by `speaker`
        /// carries it. A turn of which the call carries nothing forms no
        /// message, and neither does one of blank texts alone, whose bytes
        /// still count, since they may go on in a reply cut short.
        fn cost(speaker: effects.ParticipantId, turn: Turn) effects.format.Cost {
            const beside: u32 = if (speaks(speaker, turn)) message_cost else 0;

            return .{ .tokens = estimate(textLen(speaker, turn)) +| beside, .exact = false };
        }

        /// The tokens of `len` bytes of text, rounded up, and more than
        /// any window holds for a text too long to count.
        fn estimate(len: usize) u32 {
            const most = std.math.maxInt(u32);
            const scaled = std.math.mul(usize, len, rate.tokens) catch return most;
            const tokens = scaled / rate.bytes + @intFromBool(scaled % rate.bytes != 0);

            return std.math.cast(u32, tokens) orelse most;
        }
    };
}

/// The messages of a request. Consecutive turns of one role form one
/// message, and a turn of which the call carries nothing forms none. A
/// blank text is passed over, unless it parts two pieces of a reply cut
/// short. A turn that continues a reply cut short begins where that reply
/// stopped, in the same text. A request that would end with a reply of the
/// speaker is closed with a message of its own. One reply ends its request:
/// the one cut short, for an endpoint that continues a reply, `prefill`,
/// and it goes without the whitespace at its end. A request that would
/// hold no message is opened with one. The result lives in `arena` or in
/// static memory.
pub fn messages(arena: Allocator, prefill: bool, request: Generate) Allocator.Error![]const Message {
    var list: std.ArrayList(Message) = .empty;
    var texts: std.ArrayList([]const u8) = .empty;
    var current: ?Role = null;
    // The turn that the last text is of.
    var spoke: ?usize = null;
    // The blank texts passed over since the last text. They stand before
    // what goes on in it.
    var pending: []const u8 = "";

    for (request.transcript, 0..) |turn, index| {
        const of = role(request.speaker, turn);

        // The turn before was cut short by this author, and its text is
        // the last, so the first text here goes on in it.
        var continues = index != 0 and spoke == index - 1 and
            request.transcript[index - 1].incomplete and
            request.transcript[index - 1].author.eql(turn.author);

        for (turn.parts) |part| {
            const text = carried(request.speaker, turn, part) orelse continue;

            if (continues) {
                const cut = &texts.items[texts.items.len - 1];

                cut.* = try std.mem.concat(arena, u8, &.{ cut.*, pending, text });
                pending = "";
                spoke = index;
                continues = false;

                continue;
            }

            if (blank(text)) {
                pending = try std.mem.concat(arena, u8, &.{ pending, text });

                continue;
            }

            pending = "";
            spoke = index;

            if (current) |before| {
                if (before != of) try list.append(arena, .{ .role = before, .texts = try texts.toOwnedSlice(arena) });
            }

            current = of;

            try texts.append(arena, text);
        }
    }

    const last = current orelse return &.{.{ .role = .other, .texts = &.{opening} }};
    const cut = last == .speaker and request.transcript[spoke.?].incomplete;

    // The endpoint goes on in a reply cut short, and may refuse one that
    // ends with whitespace, which it writes again as it goes on.
    if (cut and prefill) {
        const end = &texts.items[texts.items.len - 1];

        end.* = trimmed(end.*);
    }

    try list.append(arena, .{ .role = last, .texts = try texts.toOwnedSlice(arena) });

    if (last == .speaker and !(cut and prefill)) {
        try list.append(arena, .{ .role = .other, .texts = if (cut) &.{continuing} else &.{closing} });
    }

    return list.items;
}

/// The participants, the turns, and the request that the tests of the chat
/// formats share. Outside a test it is nothing.
pub const sample = if (@import("builtin").is_test) struct {
    pub const ann: effects.ParticipantId = .{ .bytes = @splat(0xa1) };
    pub const bo: effects.ParticipantId = .{ .bytes = @splat(0xb0) };

    pub fn said(author: effects.ParticipantId, comptime text: []const u8) Turn {
        return .{ .author = author, .name = "", .parts = &.{.{ .visibility = .all, .content = .{ .text = text } }} };
    }

    pub fn asked(speaker: effects.ParticipantId, turns: []const Turn) Generate {
        return .{ .generation = .{ .bytes = @splat(0x9e) }, .speaker = speaker, .reply = 512, .transcript = turns };
    }
} else struct {};

const testing = std.testing;

const ann = sample.ann;
const bo = sample.bo;
const cy: effects.ParticipantId = .{ .bytes = @splat(0xc7) };
const said = sample.said;
const asked = sample.asked;

/// A turn of Bo that begins with a thought.
const thoughtful: Turn = .{ .author = bo, .name = "Bo", .parts = &.{
    .{ .visibility = .{ .only = &.{bo} }, .content = .{ .text = "She is early." } },
    .{ .visibility = .all, .content = .{ .text = "Good morning." } },
} };

/// A turn of Ann that whispers to Bo.
const whispered: Turn = .{ .author = ann, .name = "Ann", .parts = &.{
    .{ .visibility = .{ .only = &.{bo} }, .content = .{ .text = "Not a word to Cy." } },
} };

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

test "what the speaker hid for some is no thought, and a call carries it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    // Bo whispers to Ann, and keeps a thought to itself.
    const aside: Turn = .{ .author = bo, .name = "Bo", .parts = &.{
        .{ .visibility = .{ .only = &.{ ann, bo } }, .content = .{ .text = "Meet me at noon." } },
        .{ .visibility = .{ .only = &.{bo} }, .content = .{ .text = "She will not come." } },
        .{ .visibility = .{ .only = &.{} }, .content = .{ .text = "Nobody sees this." } },
    } };

    const made = try messages(arena.allocator(), true, asked(bo, &.{aside}));

    try testing.expectEqual(@as(usize, 2), made.len);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "Meet me at noon.", "Nobody sees this." }), made[0].texts);
    try testing.expectEqual(@as(usize, 33), textLen(bo, aside));
}

test "a turn costs its text and what a message takes, and nothing when a call carries none of it" {
    try testing.expectEqual(effects.format.Cost{ .tokens = 2 + message_cost, .exact = false }, Common.cost(bo, said(ann, "Hello.")));
    try testing.expectEqual(effects.format.Cost{ .tokens = 3 + message_cost, .exact = false }, Common.cost(bo, said(ann, "Hello!!")));
    try testing.expectEqual(effects.format.Cost{ .tokens = 5 + message_cost, .exact = false }, Common.cost(bo, thoughtful));
    try testing.expectEqual(effects.format.Cost{ .tokens = 9 + message_cost, .exact = false }, Common.cost(ann, thoughtful));
    try testing.expectEqual(effects.format.Cost{ .tokens = 0, .exact = false }, Common.cost(bo, said(ann, "")));
}

test "what the measure adds to a request is the longest turn that the format adds to one" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    // Each request below gets one added turn and no second, and none
    // costs more than the measure adds; the turn that asks to continue
    // costs just that.
    var cut = said(bo, "Good mor");

    cut.incomplete = true;

    const added = [_]struct { []const Turn, []const u8 }{
        .{ &.{}, opening },
        .{ &.{said(bo, "Good morning.")}, closing },
        .{ &.{cut}, continuing },
    };

    var most: u32 = 0;

    for (added) |one| {
        const turns, const text = one;
        const made = try messages(arena.allocator(), false, asked(bo, turns));
        const last = made[made.len - 1];

        try testing.expectEqual(turns.len + 1, made.len);
        try testing.expectEqual(Role.other, last.role);
        try testing.expectEqualDeep(@as([]const []const u8, &.{text}), last.texts);

        const turn: Turn = .{ .author = ann, .name = "", .parts = &.{.{ .visibility = .all, .content = .{ .text = text } }} };

        most = @max(most, Common.cost(bo, turn).tokens);
    }

    try testing.expectEqual(effects.format.Cost{ .tokens = most, .exact = false }, measure.added);
    try testing.expectEqual(@as(u32, 17 + message_cost), measure.added.tokens);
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
}

test "a request that would hold no message is opened with one" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const silent: Turn = .{ .author = bo, .name = "Bo", .parts = thoughtful.parts[0..1] };

    for ([_][]const Turn{ &.{}, &.{silent}, &.{ said(ann, ""), silent } }) |turns| {
        for ([_]bool{ false, true }) |prefill| {
            const made = try messages(arena.allocator(), prefill, asked(bo, turns));

            try testing.expectEqual(@as(usize, 1), made.len);
            try testing.expectEqual(Role.other, made[0].role);
            try testing.expectEqualDeep(@as([]const []const u8, &.{opening}), made[0].texts);
        }
    }
}

test "a blank text forms no message, and goes on in a reply cut short" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const spaced: Turn = .{ .author = ann, .name = "Ann", .parts = &.{
        .{ .visibility = .all, .content = .{ .text = " \t\r\n" } },
        .{ .visibility = .all, .content = .{ .text = "Bo?" } },
        .{ .visibility = .all, .content = .{ .text = "\u{a0}\u{3000}\u{2028}\u{85}\x1f" } },
    } };

    // A reply of whitespace alone stands between two turns of Ann, which
    // form one message without it.
    const made = try messages(arena.allocator(), true, asked(bo, &.{ said(ann, "Hello."), said(bo, "\n\n"), spaced }));

    try testing.expectEqual(@as(usize, 1), made.len);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "Hello.", "Bo?" }), made[0].texts);

    // A blank text counts its bytes, and a turn of blank texts alone
    // nothing beside them.
    try testing.expectEqual(effects.format.Cost{ .tokens = 6 + message_cost, .exact = false }, Common.cost(bo, spaced));
    try testing.expectEqual(effects.format.Cost{ .tokens = 1, .exact = false }, Common.cost(bo, said(bo, "\n\n")));

    // A request of blank turns alone holds no message.
    const opened = try messages(arena.allocator(), false, asked(bo, &.{said(ann, " ")}));

    try testing.expectEqualDeep(@as([]const []const u8, &.{opening}), opened[0].texts);

    // A zero-width space and a byte order mark are no whitespace to a
    // provider, and bytes that are no text are not judged.
    for ([_][]const u8{ "\u{200b}", "\u{feff}", "\u{180e}", "\xff", " a " }) |text| try testing.expect(!blank(text));

    // Between two pieces of one reply a blank text is what parts them.
    var cut = said(bo, "Good");

    cut.incomplete = true;

    var gap = said(bo, " ");

    gap.incomplete = true;

    const joined = try messages(arena.allocator(), true, asked(bo, &.{ cut, gap, said(bo, "morning.") }));

    try testing.expectEqualDeep(@as([]const []const u8, &.{"Good morning."}), joined[0].texts);

    // So is one that ends the piece cut short, behind a thought.
    const trailed: Turn = .{ .author = bo, .name = "Bo", .incomplete = true, .parts = &.{
        .{ .visibility = .all, .content = .{ .text = "Let me look." } },
        .{ .visibility = .{ .only = &.{bo} }, .content = .{ .text = "Where is it?" } },
        .{ .visibility = .all, .content = .{ .text = "\n" } },
        .{ .visibility = .all, .content = .{ .text = "\n" } },
    } };

    const parted = try messages(arena.allocator(), true, asked(bo, &.{ trailed, said(bo, "Found it.") }));

    try testing.expectEqualDeep(@as([]const []const u8, &.{"Let me look.\n\nFound it."}), parted[0].texts);

    // A blank text that nothing goes on in is gone with the next text.
    const apart = try messages(arena.allocator(), true, asked(bo, &.{ trailed, said(ann, "Well?"), said(bo, "Found it.") }));

    try testing.expectEqual(@as(usize, 4), apart.len);
    try testing.expectEqualDeep(@as([]const []const u8, &.{"Let me look."}), apart[0].texts);
    try testing.expectEqualDeep(@as([]const []const u8, &.{"Found it."}), apart[2].texts);
}

test "a request that ends with a reply of the speaker is closed, unless the endpoint continues a reply cut short" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    // A reply that came to its end is followed by the next message,
    // whatever the endpoint continues.
    const turns = [_]Turn{ said(ann, "Hello."), said(bo, "Good mor \n") };

    for ([_]bool{ false, true }) |prefill| {
        const closed = try messages(arena.allocator(), prefill, asked(bo, &turns));

        try testing.expectEqual(@as(usize, 3), closed.len);
        try testing.expectEqual(Role.other, closed[2].role);
        try testing.expectEqualDeep(@as([]const []const u8, &.{"Good mor \n"}), closed[1].texts);
        try testing.expectEqualDeep(@as([]const []const u8, &.{closing}), closed[2].texts);
    }

    // A reply that was cut short is asked to go on, and no new one.
    var cut = turns;

    cut[1].incomplete = true;

    const resumed = try messages(arena.allocator(), false, asked(bo, &cut));

    try testing.expectEqualDeep(@as([]const []const u8, &.{"Good mor \n"}), resumed[1].texts);
    try testing.expectEqualDeep(@as([]const []const u8, &.{continuing}), resumed[2].texts);

    // An endpoint that continues a reply is given the cut one as the end
    // of its request, without the whitespace at the end of the reply.
    const open = try messages(arena.allocator(), true, asked(bo, &cut));

    try testing.expectEqual(@as(usize, 2), open.len);
    try testing.expectEqual(Role.speaker, open[1].role);
    try testing.expectEqualDeep(@as([]const []const u8, &.{"Good mor"}), open[1].texts);
    try testing.expectEqualStrings("Good\u{a0}mor", trimmed("Good\u{a0}mor\u{3000}\t"));
    try testing.expectEqualStrings("mor\xff ", trimmed("mor\xff "));

    // The cut reply is the one that the last text is of, whatever follows
    // it without a text of its own.
    const silent: Turn = .{ .author = bo, .name = "Bo", .parts = thoughtful.parts[0..1] };
    const trailed = try messages(arena.allocator(), false, asked(bo, &.{ cut[0], cut[1], silent }));

    try testing.expectEqualDeep(@as([]const []const u8, &.{continuing}), trailed[2].texts);

    // To another speaker the same reply is a turn of someone else.
    try testing.expectEqual(@as(usize, 1), (try messages(arena.allocator(), false, asked(cy, &turns))).len);
}

test "a turn that continues a reply cut short goes on in its text" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var cut = said(bo, "Good mor");

    cut.incomplete = true;

    // The second part of the continuation is a text of its own.
    const rest: Turn = .{ .author = bo, .name = "Bo", .parts = &.{
        .{ .visibility = .{ .only = &.{bo} }, .content = .{ .text = "Where was I?" } },
        .{ .visibility = .all, .content = .{ .text = "ning" } },
        .{ .visibility = .all, .content = .{ .text = "You are early." } },
    } };

    var again = said(bo, ", Ann.");

    again.incomplete = true;

    const joined = try messages(arena.allocator(), true, asked(bo, &.{ said(ann, "Hello."), cut, rest }));

    try testing.expectEqual(@as(usize, 3), joined.len);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "Good morning", "You are early." }), joined[1].texts);

    // A reply cut twice goes on twice.
    const twice = try messages(arena.allocator(), true, asked(bo, &.{ cut, again, said(bo, " Sit.") }));

    try testing.expectEqualDeep(@as([]const []const u8, &.{"Good mor, Ann. Sit."}), twice[0].texts);

    // A reply that came to its end is not continued, and neither is one
    // that another author follows or of which the call carries nothing.
    const whole = try messages(arena.allocator(), true, asked(bo, &.{ said(bo, "Good morning."), said(bo, "Sit.") }));

    try testing.expectEqualDeep(@as([]const []const u8, &.{ "Good morning.", "Sit." }), whole[0].texts);

    var silent: Turn = .{ .author = bo, .name = "Bo", .parts = thoughtful.parts[0..1] };

    silent.incomplete = true;

    const apart = try messages(arena.allocator(), true, asked(bo, &.{ cut, said(ann, "Yes?"), said(bo, "Hm."), silent, said(bo, "Sit.") }));

    try testing.expectEqual(@as(usize, 4), apart.len);
    try testing.expectEqualDeep(@as([]const []const u8, &.{"Good mor"}), apart[0].texts);
    try testing.expectEqualDeep(@as([]const []const u8, &.{"Yes?"}), apart[1].texts);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "Hm.", "Sit." }), apart[2].texts);
}

test "an estimate rounds up, and a text too long to count takes more than any window" {
    try testing.expectEqual(@as(u32, 0), Common.estimate(0));
    try testing.expectEqual(@as(u32, 1), Common.estimate(1));
    try testing.expectEqual(@as(u32, 1), Common.estimate(common.bytes));
    try testing.expectEqual(@as(u32, 2), Common.estimate(common.bytes + 1));

    // A rate of five bytes to two tokens counts a part of a pair as a
    // token of its own.
    const dense = Measured(.{ .bytes = 5, .tokens = 2 });

    try testing.expectEqual(@as(u32, 1), dense.estimate(1));
    try testing.expectEqual(@as(u32, 2), dense.estimate(5));
    try testing.expectEqual(@as(u32, 3), dense.estimate(6));
    try testing.expectEqual(@as(u32, 400), dense.estimate(1000));
    try testing.expectEqual(effects.format.Cost{ .tokens = 3 + message_cost, .exact = false }, dense.measure.turn(bo, said(ann, "Hello.")));
    try testing.expectEqual(@as(u32, 20 + message_cost), dense.measure.added.tokens);

    // Only a length wider than the count can pass it.
    if (@bitSizeOf(usize) > 32) try testing.expectEqual(@as(u32, std.math.maxInt(u32)), Common.estimate(std.math.maxInt(usize)));
}
