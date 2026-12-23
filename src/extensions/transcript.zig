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
pub const opening: []const u8 = "Begin the conversation.";

/// What closes a request that would end with a reply of the speaker, for
/// an endpoint that continues no reply it is given: after a reply that was
/// cut short, and after one that came to its end.
pub const continuing: []const u8 = "Continue your last message from where it stopped.";
pub const closing: []const u8 = "Write your next message.";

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

/// A text without the whitespace at its end. Bytes that are no text are
/// not judged.
fn trimmed(text: []const u8) []const u8 {
    const view = std.unicode.Utf8View.init(text) catch return text;

    var codepoints = view.iterator();
    var end: usize = 0;

    while (codepoints.nextCodepoint()) |codepoint| {
        if (!effects.whitespace(codepoint)) end = codepoints.i;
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

        if (!effects.whitespace(codepoint)) return false;

        rest = rest[len..];
    }

    return true;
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
const message_cost: u32 = 4;

const Common = Measured(common);

/// The measure of a chat format that counts at the common rate.
pub const measure: effects.format.Measure = Common.measure;

/// The measure of a chat format whose provider takes `rate`.
pub fn Measured(comptime rate: Rate) type {
    return struct {
        /// What the format adds to a request is the turn that `write`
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
            var len: usize = 0;
            var speaks = false;

            for (turn.parts) |part| {
                const text = carried(speaker, turn, part) orelse continue;

                len += text.len;
                speaks = speaks or !blank(text);
            }

            const beside: u32 = if (speaks) message_cost else 0;

            return .{ .tokens = estimate(len) +| beside, .exact = false };
        }

        /// The tokens of `len` bytes of text, rounded up, and more than
        /// any window holds for a text too long to count.
        fn estimate(len: u64) u32 {
            return std.math.lossyCast(u32, @divCeil(len *| rate.tokens, rate.bytes));
        }
    };
}

/// The history of a request as a call carries it.
pub const Written = struct {
    messages: []const Message,
    /// The node of the reply that the request ends with, when it does.
    resumes: ?effects.NodeId = null,
};

/// Writes the messages of a request. Consecutive turns of one role form one
/// message, and a turn of which the call carries nothing forms none. A
/// blank text is passed over, unless it parts two pieces of a reply cut
/// short. A turn that continues a reply cut short begins where that reply
/// stopped, in the same text, and a turn between them that says nothing
/// does not part them. A request that would end with a reply of the
/// speaker is closed with a message of its own. One reply ends its request:
/// the one cut short, for an endpoint that continues a reply, `prefill`,
/// and it goes without the whitespace at its end; what the provider then
/// wrote stands in the place of that. A request that would hold no message
/// is opened with one. The result lives in `arena` or in static memory.
pub fn write(arena: Allocator, quirks: effects.format.Quirks, request: Generate) Allocator.Error!Written {
    var list: std.ArrayList(Message) = .empty;
    var texts: std.ArrayList([]const u8) = .empty;
    // The turn that the last text is of.
    var spoke: ?usize = null;
    // The blank texts that its author said since. They stand before what
    // goes on in it.
    var pending: []const u8 = "";

    for (request.transcript, 0..) |turn, index| {
        const of = role(request.speaker, turn);

        // The last text is of a reply in which this author was cut short,
        // so the first text here goes on in it. The request for this turn
        // asked for that, whatever silent turns stood behind the reply.
        var continues = if (spoke) |at|
            request.transcript[at].incomplete and request.transcript[at].author.eql(turn.author)
        else
            false;

        for (turn.parts) |part| {
            const text = carried(request.speaker, turn, part) orelse continue;

            if (continues) {
                const cut = texts.lastPtr().?;
                const resumes = if (turn.resumes) |node| node.eql(request.transcript[spoke.?].node) else false;

                cut.* = try std.mem.concat(arena, u8, if (resumes) &.{ trimmed(cut.*), text } else &.{ cut.*, pending, text });
                pending = "";
                spoke = index;
                continues = false;

                continue;
            }

            if (blank(text)) {
                if (spoke) |at| {
                    if (request.transcript[at].author.eql(turn.author)) pending = try std.mem.concat(arena, u8, &.{ pending, text });
                }

                continue;
            }

            if (spoke) |at| {
                const before = role(request.speaker, request.transcript[at]);

                if (before != of) try list.append(arena, .{ .role = before, .texts = try texts.toOwnedSlice(arena) });
            }

            pending = "";
            spoke = index;

            try texts.append(arena, text);
        }
    }

    const ending = request.transcript[spoke orelse return .{ .messages = &.{.{ .role = .other, .texts = &.{opening} }} }];
    const last = role(request.speaker, ending);
    const cut = last == .speaker and ending.incomplete;
    const resumed = cut and quirks.prefill;

    // The endpoint goes on in a reply cut short, and may refuse one that
    // ends with whitespace, which it writes again as it goes on.
    if (resumed) {
        const end = texts.lastPtr().?;

        end.* = trimmed(end.*);
    }

    try list.append(arena, .{ .role = last, .texts = try texts.toOwnedSlice(arena) });

    if (last == .speaker and !resumed) {
        try list.append(arena, .{ .role = .other, .texts = if (cut) &.{continuing} else &.{closing} });
    }

    return .{ .messages = list.items, .resumes = if (resumed) ending.node else null };
}

/// The participants, the turns, and the request that the tests of the chat
/// formats share. Outside a test it is nothing.
pub const sample = if (@import("builtin").is_test) struct {
    pub const ann: effects.ParticipantId = .{ .bytes = @splat(0xa1) };
    pub const bo: effects.ParticipantId = .{ .bytes = @splat(0xb0) };

    /// The node of every turn whose test does not ask for it.
    pub const some_node: effects.NodeId = .{ .bytes = @splat(0x0e) };

    pub fn said(author: effects.ParticipantId, comptime text: []const u8) Turn {
        return .{ .node = sample.some_node, .author = author, .name = "", .parts = &.{.{ .visibility = .all, .content = .{ .text = text } }} };
    }

    /// As `said`, and cut short after it.
    pub fn began(author: effects.ParticipantId, comptime text: []const u8) Turn {
        var turn = sample.said(author, text);

        turn.incomplete = true;

        return turn;
    }

    pub fn asked(speaker: effects.ParticipantId, turns: []const Turn) Generate {
        return .{ .generation = .{ .bytes = @splat(0x9e) }, .speaker = speaker, .reply = 512, .transcript = turns };
    }
} else struct {};

const testing = std.testing;

const ann = sample.ann;
const bo = sample.bo;
const cy: effects.ParticipantId = .{ .bytes = @splat(0xc7) };
const asked = sample.asked;
const began = sample.began;
const said = sample.said;
const some_node = sample.some_node;

fn messages(arena: Allocator, quirks: effects.format.Quirks, request: Generate) Allocator.Error![]const Message {
    return (try write(arena, quirks, request)).messages;
}

/// A turn of Bo that begins with a thought.
const thoughtful: Turn = .{ .node = some_node, .author = bo, .name = "Bo", .parts = &.{
    .{ .visibility = .{ .only = &.{bo} }, .content = .{ .text = "She is early." } },
    .{ .visibility = .all, .content = .{ .text = "Good morning." } },
} };

/// A turn of Bo that is a thought and nothing else.
const silent: Turn = .{ .node = some_node, .author = bo, .name = "Bo", .parts = thoughtful.parts[0..1] };

/// A turn of Ann that whispers to Bo.
const whispered: Turn = .{ .node = some_node, .author = ann, .name = "Ann", .parts = &.{
    .{ .visibility = .{ .only = &.{bo} }, .content = .{ .text = "Not a word to Cy." } },
} };

fn expectTexts(expected: []const []const u8, message: Message) !void {
    try testing.expectEqualDeep(expected, message.texts);
}

test "consecutive turns of one role form one message" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const made = try messages(arena.allocator(), .{}, asked(bo, &.{
        said(ann, "Hello."),
        said(cy, "Hi, Ann."),
        said(bo, "Good "),
        said(bo, "morning."),
        said(ann, "You are early."),
    }));

    try testing.expectEqual(3, made.len);
    try testing.expectEqual(.other, made[0].role);
    try expectTexts(&.{ "Hello.", "Hi, Ann." }, made[0]);
    try testing.expectEqual(.speaker, made[1].role);
    try expectTexts(&.{ "Good ", "morning." }, made[1]);
    try testing.expectEqual(.other, made[2].role);
    try expectTexts(&.{"You are early."}, made[2]);
}

test "a call carries no thought of its speaker, and what was hidden for the speaker by another" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const made = try messages(arena.allocator(), .{}, asked(bo, &.{ thoughtful, whispered }));

    try testing.expectEqual(2, made.len);
    try expectTexts(&.{"Good morning."}, made[0]);
    try expectTexts(&.{"Not a word to Cy."}, made[1]);

    try testing.expectEqual(5 + message_cost, Common.cost(bo, thoughtful).tokens);
    try testing.expectEqual(6 + message_cost, Common.cost(bo, whispered).tokens);
}

test "what the speaker hid for some is no thought, and a call carries it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    // Bo whispers to Ann, and keeps a thought to itself.
    const aside: Turn = .{ .node = some_node, .author = bo, .name = "Bo", .parts = &.{
        .{ .visibility = .{ .only = &.{ ann, bo } }, .content = .{ .text = "Meet me at noon." } },
        .{ .visibility = .{ .only = &.{bo} }, .content = .{ .text = "She will not come." } },
        .{ .visibility = .{ .only = &.{} }, .content = .{ .text = "Nobody sees this." } },
    } };

    const made = try messages(arena.allocator(), .{ .prefill = true }, asked(bo, &.{aside}));

    try testing.expectEqual(2, made.len);
    try expectTexts(&.{ "Meet me at noon.", "Nobody sees this." }, made[0]);
    try testing.expectEqual(11 + message_cost, Common.cost(bo, aside).tokens);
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
    const added = [_]struct { []const Turn, []const u8 }{
        .{ &.{}, opening },
        .{ &.{said(bo, "Good morning.")}, closing },
        .{ &.{began(bo, "Good mor")}, continuing },
    };

    var most: u32 = 0;

    for (added) |one| {
        const turns, const text = one;
        const made = try messages(arena.allocator(), .{}, asked(bo, turns));
        const last = made[made.len - 1];

        try testing.expectEqual(turns.len + 1, made.len);
        try testing.expectEqual(.other, last.role);
        try expectTexts(&.{text}, last);

        const turn: Turn = .{ .node = some_node, .author = ann, .name = "", .parts = &.{.{ .visibility = .all, .content = .{ .text = text } }} };

        most = @max(most, Common.cost(bo, turn).tokens);
    }

    try testing.expectEqual(effects.format.Cost{ .tokens = most, .exact = false }, measure.added);
    try testing.expectEqual(17 + message_cost, measure.added.tokens);
}

test "a turn of which a call carries nothing forms no message" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const made = try messages(arena.allocator(), .{}, asked(bo, &.{
        said(ann, "Hello."),
        silent,
        said(ann, ""),
        said(ann, "Bo?"),
    }));

    try testing.expectEqual(1, made.len);
    try expectTexts(&.{ "Hello.", "Bo?" }, made[0]);
    try testing.expectEqual(0, Common.cost(bo, silent).tokens);
}

test "a request that would hold no message is opened with one" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    for ([_][]const Turn{ &.{}, &.{silent}, &.{ said(ann, ""), silent } }) |turns| {
        for ([_]bool{ false, true }) |prefill| {
            const made = try messages(arena.allocator(), .{ .prefill = prefill }, asked(bo, turns));

            try testing.expectEqual(1, made.len);
            try testing.expectEqual(.other, made[0].role);
            try expectTexts(&.{opening}, made[0]);
        }
    }
}

test "a blank text forms no message, and goes on in a reply cut short" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const spaced: Turn = .{ .node = some_node, .author = ann, .name = "Ann", .parts = &.{
        .{ .visibility = .all, .content = .{ .text = " \t\r\n" } },
        .{ .visibility = .all, .content = .{ .text = "Bo?" } },
        .{ .visibility = .all, .content = .{ .text = "\u{a0}\u{3000}\u{2028}\u{85}\x1f" } },
    } };

    // A reply of whitespace alone stands between two turns of Ann, which
    // form one message without it.
    const made = try messages(arena.allocator(), .{ .prefill = true }, asked(bo, &.{ said(ann, "Hello."), said(bo, "\n\n"), spaced }));

    try testing.expectEqual(1, made.len);
    try expectTexts(&.{ "Hello.", "Bo?" }, made[0]);

    // A blank text counts its bytes, and a turn of blank texts alone
    // nothing beside them.
    try testing.expectEqual(effects.format.Cost{ .tokens = 6 + message_cost, .exact = false }, Common.cost(bo, spaced));
    try testing.expectEqual(effects.format.Cost{ .tokens = 1, .exact = false }, Common.cost(bo, said(bo, "\n\n")));

    // A request of blank turns alone holds no message.
    const opened = try messages(arena.allocator(), .{}, asked(bo, &.{said(ann, " ")}));

    try expectTexts(&.{opening}, opened[0]);

    // A zero-width space and a byte order mark are no whitespace to a
    // provider, and bytes that are no text are not judged.
    for ([_][]const u8{ "\u{200b}", "\u{feff}", "\u{180e}", "\xff", " a " }) |text| try testing.expect(!blank(text));

    // Between two pieces of one reply a blank text is what parts them.
    const joined = try messages(arena.allocator(), .{ .prefill = true }, asked(bo, &.{ began(bo, "Good"), began(bo, " "), said(bo, "morning.") }));

    try expectTexts(&.{"Good morning."}, joined[0]);

    // So is one that ends the piece cut short, behind a thought.
    const trailed: Turn = .{ .node = some_node, .author = bo, .name = "Bo", .incomplete = true, .parts = &.{
        .{ .visibility = .all, .content = .{ .text = "Let me look." } },
        .{ .visibility = .{ .only = &.{bo} }, .content = .{ .text = "Where is it?" } },
        .{ .visibility = .all, .content = .{ .text = "\n" } },
        .{ .visibility = .all, .content = .{ .text = "\n" } },
    } };

    const parted = try messages(arena.allocator(), .{ .prefill = true }, asked(bo, &.{ trailed, said(bo, "Found it.") }));

    try expectTexts(&.{"Let me look.\n\nFound it."}, parted[0]);

    // A blank text that nothing goes on in is gone with the next text.
    const apart = try messages(arena.allocator(), .{ .prefill = true }, asked(bo, &.{ trailed, said(ann, "Well?"), said(bo, "Found it.") }));

    try testing.expectEqual(4, apart.len);
    try expectTexts(&.{"Let me look."}, apart[0]);
    try expectTexts(&.{"Found it."}, apart[2]);
}

test "a request that ends with a reply of the speaker is closed, unless the endpoint continues a reply cut short" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    // A reply that came to its end is followed by the next message,
    // whatever the endpoint continues.
    const turns = [_]Turn{ said(ann, "Hello."), said(bo, "Good mor \n") };

    for ([_]bool{ false, true }) |prefill| {
        const closed = try messages(arena.allocator(), .{ .prefill = prefill }, asked(bo, &turns));

        try testing.expectEqual(3, closed.len);
        try testing.expectEqual(.other, closed[2].role);
        try expectTexts(&.{"Good mor \n"}, closed[1]);
        try expectTexts(&.{closing}, closed[2]);
    }

    // A reply that was cut short is asked to go on, and no new one.
    const cut = [_]Turn{ turns[0], began(bo, "Good mor \n") };
    const resumed = try messages(arena.allocator(), .{}, asked(bo, &cut));

    try expectTexts(&.{"Good mor \n"}, resumed[1]);
    try expectTexts(&.{continuing}, resumed[2]);

    // An endpoint that continues a reply is given the cut one as the end
    // of its request, without the whitespace at the end of the reply.
    const open = try messages(arena.allocator(), .{ .prefill = true }, asked(bo, &cut));

    try testing.expectEqual(2, open.len);
    try testing.expectEqual(.speaker, open[1].role);
    try expectTexts(&.{"Good mor"}, open[1]);
    try testing.expectEqualStrings("Good\u{a0}mor", trimmed("Good\u{a0}mor\u{3000}\t"));
    try testing.expectEqualStrings("mor\xff ", trimmed("mor\xff "));

    // The cut reply is the one that the last text is of, whatever follows
    // it without a text of its own.
    const trailed = try messages(arena.allocator(), .{}, asked(bo, &.{ cut[0], cut[1], silent }));

    try expectTexts(&.{continuing}, trailed[2]);

    // To another speaker the same reply is a turn of someone else.
    try testing.expectEqual(1, (try messages(arena.allocator(), .{}, asked(cy, &turns))).len);
}

test "a turn that continues a reply cut short goes on in its text" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const cut = began(bo, "Good mor");

    // The second part of the continuation is a text of its own.
    const rest: Turn = .{ .node = some_node, .author = bo, .name = "Bo", .parts = &.{
        .{ .visibility = .{ .only = &.{bo} }, .content = .{ .text = "Where was I?" } },
        .{ .visibility = .all, .content = .{ .text = "ning" } },
        .{ .visibility = .all, .content = .{ .text = "You are early." } },
    } };

    const joined = try messages(arena.allocator(), .{ .prefill = true }, asked(bo, &.{ said(ann, "Hello."), cut, rest }));

    try testing.expectEqual(3, joined.len);
    try expectTexts(&.{ "Good morning", "You are early." }, joined[1]);

    // A reply cut twice goes on twice.
    const twice = try messages(arena.allocator(), .{ .prefill = true }, asked(bo, &.{ cut, began(bo, ", Ann."), said(bo, " Sit.") }));

    try expectTexts(&.{"Good mor, Ann. Sit."}, twice[0]);

    var unspoken = silent;

    unspoken.incomplete = true;

    // A turn between that says nothing parts nothing, whether it is a
    // thought, one that was cut short as well, or a blank of someone else.
    for ([_]Turn{ silent, unspoken, said(ann, " ") }) |between| {
        const across = try messages(arena.allocator(), .{}, asked(bo, &.{ cut, between, said(bo, "ning.") }));

        try expectTexts(&.{"Good morning."}, across[0]);
    }

    // A reply that came to its end is not continued, and neither is one
    // that another author follows or of which the call carries nothing.
    const whole = try messages(arena.allocator(), .{ .prefill = true }, asked(bo, &.{ said(bo, "Good morning."), said(bo, "Sit.") }));

    try expectTexts(&.{ "Good morning.", "Sit." }, whole[0]);

    const apart = try messages(arena.allocator(), .{ .prefill = true }, asked(bo, &.{ cut, said(ann, "Yes?"), said(bo, "Hm."), unspoken, said(bo, "Sit.") }));

    try testing.expectEqual(4, apart.len);
    try expectTexts(&.{"Good mor"}, apart[0]);
    try expectTexts(&.{"Yes?"}, apart[1]);
    try expectTexts(&.{ "Hm.", "Sit." }, apart[2]);

    // To Cy both speak in the same role, and Ann does not go on for Bo.
    const heard = try messages(arena.allocator(), .{}, asked(cy, &.{ cut, said(ann, "Yes?") }));

    try expectTexts(&.{ "Good mor", "Yes?" }, heard[0]);
}

test "a reply that the provider went on in is resumed in the place of the whitespace it was not sent" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const first: effects.NodeId = .{ .bytes = @splat(0x01) };
    const second: effects.NodeId = .{ .bytes = @splat(0x02) };
    const third: effects.NodeId = .{ .bytes = @splat(0x03) };

    // Blank texts behind a thought end the first reply.
    const cut: Turn = .{ .node = first, .author = bo, .name = "Bo", .incomplete = true, .parts = &.{
        .{ .visibility = .all, .content = .{ .text = "Let me look. " } },
        .{ .visibility = .{ .only = &.{bo} }, .content = .{ .text = "Where is it?" } },
        .{ .visibility = .all, .content = .{ .text = "\n" } },
    } };

    var rest = began(bo, "\n\nHere, \u{a0}");
    var last = said(bo, "Ann.");

    rest.node = second;
    rest.resumes = first;
    last.node = third;
    last.resumes = second;

    // Each request names what it ends with, and the next one holds what
    // that one held and what the provider wrote after it.
    const turns = [_]Turn{ cut, rest, last };
    const texts = [_][]const u8{ "Let me look.", "Let me look.\n\nHere,", "Let me look.\n\nHere,Ann." };

    for (texts, [_]?effects.NodeId{ first, second, null }, 1..) |text, resumes, len| {
        const written = try write(arena.allocator(), .{ .prefill = true }, asked(bo, turns[0..len]));

        try expectTexts(&.{text}, written.messages[0]);
        try testing.expectEqual(resumes, written.resumes);
    }

    // The reply is named and not the thought that stands behind it.
    try testing.expectEqual(first, (try write(arena.allocator(), .{ .prefill = true }, asked(bo, &.{ cut, silent }))).resumes);

    // A request that is closed, or that ends with a turn of another, ends
    // with no reply.
    try testing.expectEqual(null, (try write(arena.allocator(), .{}, asked(bo, turns[0..1]))).resumes);
    try testing.expectEqual(null, (try write(arena.allocator(), .{ .prefill = true }, asked(cy, turns[0..1]))).resumes);

    // A turn that goes on in the reply by itself, or that resumed another,
    // stands after the whole of it.
    for ([_]?effects.NodeId{ null, third }) |resumes| {
        rest.resumes = resumes;

        const whole = try messages(arena.allocator(), .{ .prefill = true }, asked(bo, &.{ cut, rest }));

        try expectTexts(&.{"Let me look. \n\n\nHere,"}, whole[0]);
    }
}

test "an estimate rounds up, and a text too long to count takes more than any window" {
    try testing.expectEqual(0, Common.estimate(0));
    try testing.expectEqual(1, Common.estimate(1));
    try testing.expectEqual(1, Common.estimate(common.bytes));
    try testing.expectEqual(2, Common.estimate(common.bytes + 1));

    // A rate of five bytes to two tokens counts a part of a pair as a
    // token of its own.
    const dense = Measured(.{ .bytes = 5, .tokens = 2 });

    try testing.expectEqual(1, dense.estimate(1));
    try testing.expectEqual(2, dense.estimate(5));
    try testing.expectEqual(3, dense.estimate(6));
    try testing.expectEqual(400, dense.estimate(1000));
    try testing.expectEqual(effects.format.Cost{ .tokens = 3 + message_cost, .exact = false }, dense.measure.turn(bo, said(ann, "Hello.")));
    try testing.expectEqual(20 + message_cost, dense.measure.added.tokens);

    try testing.expectEqual(std.math.maxInt(u32), Common.estimate(std.math.maxInt(u64)));
    try testing.expectEqual(std.math.maxInt(u32), dense.estimate(std.math.maxInt(u64)));
}
