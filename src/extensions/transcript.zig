// SPDX-License-Identifier: MPL-2.0

//! What the chat formats share: how the turns of a transcript become the
//! messages of a chat, and what a call carries of each.

const std = @import("std");
const effects = @import("effects");

const Allocator = std.mem.Allocator;
const Generate = effects.Request.Generate;
const Phrase = std.meta.FieldEnum(effects.Phrases);
const Turn = effects.Request.Turn;

/// Whose a message is, as the provider of the speaker sees it.
pub const Role = enum {
    other,
    speaker,
    system,

    /// As an API names it that has a role for each.
    pub fn named(whose: Role) effects.Role {
        return switch (whose) {
            .other => .user,
            .speaker => .assistant,
            .system => .system,
        };
    }
};

pub const Message = struct {
    role: Role,
    /// None of them is blank.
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

/// The words of a turn that a format adds, as the prompt has them or else
/// the format.
fn wordsOf(phrases: effects.Phrases, comptime phrase: Phrase) []const u8 {
    return @field(phrases, @tagName(phrase)) orelse switch (phrase) {
        .begin => opening,
        .@"continue" => continuing,
        .next => closing,
    };
}

/// What parts two texts of one message: an empty line.
const parting = "\n\n";

/// The texts of a message as one.
pub fn paragraphs(arena: Allocator, texts: []const []const u8) Allocator.Error![]const u8 {
    return std.mem.join(arena, parting, texts);
}

/// A parameter that a definition holds in thousandths, as the fraction that
/// it is.
pub fn fraction(thousandths: anytype) ?f64 {
    const count: f64 = @floatFromInt(thousandths orelse return null);

    return count / 1000;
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
        pub const measure: effects.format.Measure = .{ .turn = cost, .text = alone, .added = added };

        /// What a turn takes of a context window as a call by `speaker`
        /// carries it, with what parts its texts. A turn of which the call
        /// carries nothing forms no message, and neither does one of blank
        /// texts alone, whose bytes still count, since they may go on in a
        /// reply cut short.
        fn cost(speaker: effects.ParticipantId, turn: Turn) effects.format.Cost {
            var len: usize = 0;
            var spoken: usize = 0;

            for (turn.parts) |part| {
                const text = carried(speaker, turn, part) orelse continue;

                len += text.len;
                spoken += @intFromBool(!effects.blank(text));
            }

            if (spoken == 0) return .{ .tokens = estimate(len), .exact = false };

            return message(turn.label.len + len + parting.len * (spoken - 1));
        }

        /// A text that forms a message by itself.
        fn alone(text: []const u8) effects.format.Cost {
            return message(text.len);
        }

        /// The turn that `write` adds: one at most, the opening one or
        /// either of the two that close.
        fn added(phrases: effects.Phrases) effects.format.Cost {
            var longest: usize = 0;

            inline for (comptime std.enums.values(Phrase)) |phrase| longest = @max(longest, wordsOf(phrases, phrase).len);

            return message(longest);
        }

        fn message(len: usize) effects.format.Cost {
            return .{ .tokens = estimate(len) +| message_cost, .exact = false };
        }

        /// The tokens of `len` bytes of text, rounded up, and more than
        /// any window holds for a text too long to count.
        fn estimate(len: u64) u32 {
            return std.math.lossyCast(u32, @divCeil(len *| rate.tokens, rate.bytes));
        }
    };
}

/// A request as a call carries it.
pub const Written = struct {
    /// The system text before the first message, or null for none.
    system: ?[]const u8,
    /// No two in a row are of one role.
    messages: []const Message,
    /// The node of the reply that the request ends with, when it does.
    resumes: ?effects.NodeId,
};

/// Writes a request. Consecutive texts of one role form one message.
///
/// The system texts that begin the head are the system text of the API.
/// Any other goes among the messages, as a turn of another unless the
/// endpoint takes it there, `system_inside`.
///
/// A text of the tail stands before so many turns as its depth says, or
/// before the first. Where the request ends with a reply cut short, that
/// reply stays last.
///
/// The words that a format adds are at most one message. A history that says
/// nothing is opened with one. A history that ends with a reply of the
/// speaker is closed with one after the tail, unless the reply was cut
/// short and the endpoint continues it, `prefill`. The reply then goes
/// without the whitespace at its end, and what the provider wrote stands in
/// the place of that. What the speaker is to say at the very end begins a
/// reply in the same way, and is left out where nothing continues it, and
/// where a reply has begun already.
///
/// The result lives in `arena`, in the request, and in static memory.
pub fn write(arena: Allocator, quirks: effects.format.Quirks, request: Generate) Allocator.Error!Written {
    var history = try utterances(arena, request);

    if (history.items.len == 0) {
        const words = try arena.dupe([]const u8, &.{wordsOf(request.phrases, .begin)});

        try history.append(arena, .{ .role = .other, .pieces = .fromOwnedSlice(words), .turn = null });
    }

    const last = history.lastPtr().?;
    const cut = last.role == .speaker and last.turn.?.incomplete;
    const resumed = cut and quirks.prefill;

    // The endpoint goes on in a reply cut short, and may refuse one that
    // ends with whitespace, which it writes again as it goes on.
    if (resumed) last.trim();

    var system: std.ArrayList([]const u8) = .empty;
    var made: Messages = .{ .arena = arena };

    for (request.head, 0..) |text, index| {
        if (text.role == .system and index == system.items.len) {
            try system.append(arena, text.text);
        } else {
            try made.add(among(quirks, text.role), text.text);
        }
    }

    // What the speaker is to say at the very end.
    var tail = request.tail;

    while (tail.len != 0 and tail[tail.len - 1].role == .assistant and tail[tail.len - 1].depth == 0) tail.len -= 1;

    const begun = request.tail[tail.len..];

    // The turns still to come, a reply and what goes on in it being one.
    var turns: usize = 0;

    for (history.items) |utterance| turns += @intFromBool(utterance.opens);

    for (history.items) |utterance| {
        if (utterance.opens) {
            while (tail.len != 0 and @max(tail[0].depth, @intFromBool(cut)) >= turns) : (tail = tail[1..]) {
                try made.add(among(quirks, tail[0].role), tail[0].text);
            }

            turns -= 1;
        }

        try made.add(utterance.role, try utterance.whole(arena));
    }

    for (tail) |text| try made.add(among(quirks, text.role), text.text);

    if (cut and !resumed) try made.add(.other, wordsOf(request.phrases, .@"continue"));
    if (last.role == .speaker and !cut) try made.add(.other, wordsOf(request.phrases, .next));

    if (quirks.prefill and !cut) {
        for (begun, 1..) |text, count| try made.add(.speaker, if (count == begun.len) trimmed(text.text) else text.text);
    }

    return .{
        .system = if (system.items.len == 0) null else try paragraphs(arena, system.items),
        .messages = try made.finish(),
        .resumes = if (resumed) last.turn.?.node else null,
    };
}

/// Whose a text of a definition is that stands among the messages.
fn among(quirks: effects.format.Quirks, whose: effects.Role) Role {
    return switch (whose) {
        .assistant => .speaker,
        .system => if (quirks.system_inside) .system else .other,
        .user => .other,
    };
}

/// One text of the history.
const Utterance = struct {
    role: Role,
    /// What it is joined of: the label of its turn, a text that is not
    /// blank, and what goes on in that when it was cut short.
    pieces: std.ArrayList([]const u8),
    /// It is the first of its turn, and the turn goes on in no other.
    opens: bool = true,
    /// The turn that its end is of; null for the words that open a request.
    turn: ?*const Turn,

    /// Takes the whitespace from its end.
    fn trim(utterance: *Utterance) void {
        const pieces = &utterance.pieces;

        while (pieces.pop()) |piece| {
            const left = trimmed(piece);

            if (left.len != 0) return pieces.appendAssumeCapacity(left);
        }
    }

    fn whole(utterance: Utterance, arena: Allocator) Allocator.Error![]const u8 {
        const pieces = utterance.pieces.items;

        return if (pieces.len == 1) pieces[0] else std.mem.concat(arena, u8, pieces);
    }
};

/// The texts of the history that a call carries. A turn of which it carries
/// nothing gives none. A blank text is passed over, unless it parts two
/// pieces of a reply cut short. A turn that continues a reply cut short
/// begins where that reply stopped, in the same text, and a turn between
/// them that says nothing does not part them.
fn utterances(arena: Allocator, request: Generate) Allocator.Error!std.ArrayList(Utterance) {
    var list: std.ArrayList(Utterance) = .empty;
    // The blank texts that end a turn cut short. They stand before what
    // goes on in it.
    var blanks: std.ArrayList([]const u8) = .empty;

    for (request.transcript) |*turn| {
        // The last text, where it is of a reply in which this author was cut
        // short. The first text here goes on in it: the request for this turn
        // asked for that, whatever silent turns stood behind the reply.
        var cut: ?*Utterance = if (list.lastPtr()) |last|
            if (last.turn.?.incomplete and last.turn.?.author.eql(turn.author)) last else null
        else
            null;

        var opens = true;

        for (turn.parts) |part| {
            const text = carried(request.speaker, turn.*, part) orelse continue;

            if (cut) |reply| {
                const resumes = if (turn.resumes) |node| node.eql(reply.turn.?.node) else false;

                // What the provider went on with stands in the place of the
                // whitespace that it was not sent.
                if (resumes) reply.trim() else try reply.pieces.appendSlice(arena, blanks.items);

                try reply.pieces.append(arena, text);

                reply.turn = turn;
                cut = null;
                opens = false;

                blanks.clearRetainingCapacity();

                continue;
            }

            if (effects.blank(text)) {
                if (!opens and turn.incomplete) try blanks.append(arena, text);

                continue;
            }

            blanks.clearRetainingCapacity();

            var pieces: std.ArrayList([]const u8) = try .initCapacity(arena, 2);

            if (opens and turn.label.len != 0) pieces.appendAssumeCapacity(turn.label);

            pieces.appendAssumeCapacity(text);

            const whose: Role = if (turn.author.eql(request.speaker)) .speaker else .other;

            try list.append(arena, .{ .role = whose, .pieces = pieces, .opens = opens, .turn = turn });

            opens = false;
        }
    }

    return list;
}

/// Messages in the making, a text at a time. A text joins the last message
/// when it is of its role.
pub const Messages = struct {
    arena: Allocator,
    list: std.ArrayList(Message) = .empty,
    /// Whose the last message is, and its texts.
    whose: Role = .other,
    texts: std.ArrayList([]const u8) = .empty,

    pub fn add(made: *Messages, whose: Role, text: []const u8) Allocator.Error!void {
        if (made.whose != whose) try made.end();

        made.whose = whose;

        try made.texts.append(made.arena, text);
    }

    /// The messages that the texts came to.
    pub fn finish(made: *Messages) Allocator.Error![]const Message {
        try made.end();

        return made.list.items;
    }

    fn end(made: *Messages) Allocator.Error!void {
        if (made.texts.items.len == 0) return;

        try made.list.append(made.arena, .{ .role = made.whose, .texts = try made.texts.toOwnedSlice(made.arena) });
    }
};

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

    /// A turn of Bo that begins with a thought.
    pub const thoughtful: Turn = .{ .node = sample.some_node, .author = sample.bo, .name = "Bo", .parts = &.{
        .{ .visibility = .{ .only = &.{sample.bo} }, .content = .{ .text = "She is early." } },
        .{ .visibility = .all, .content = .{ .text = "Good morning." } },
    } };

    /// As `said`, and cut short after it.
    pub fn began(author: effects.ParticipantId, comptime text: []const u8) Turn {
        var turn = sample.said(author, text);

        turn.incomplete = true;

        return turn;
    }

    pub fn asked(speaker: effects.ParticipantId, turns: []const Turn) Generate {
        return .{ .generation = .{ .bytes = @splat(0x9e) }, .speaker = speaker, .reply = 512, .transcript = turns };
    }

    /// A request of Bo with a head, a tail, and every parameter.
    pub const full: Generate = .{
        .generation = .{ .bytes = @splat(0x9e) },
        .speaker = sample.bo,
        .reply = 512,
        .head = &.{
            .{ .role = .system, .text = "Bo is tall." },
            .{ .role = .system, .text = "Ann is early." },
            .{ .role = .user, .text = "It begins." },
        },
        .transcript = &.{ sample.said(sample.ann, "Hello."), sample.said(sample.bo, "Yes?"), sample.said(sample.ann, "Bo?") },
        .tail = &.{ .{ .depth = 1, .role = .system, .text = "It rains." }, .{ .depth = 0, .role = .system, .text = "Be brief." } },
        .parameters = .{
            .temperature = 700,
            .top_p = 950,
            .min_p = 50,
            .frequency_penalty = -500,
            .presence_penalty = 250,
            .repetition_penalty = 1100,
            .top_k = 40,
            .seed = std.math.maxInt(u64),
            .stop = &.{ "\n\n", "\nAnn:" },
        },
    };
} else struct {};

const testing = std.testing;

const ann = sample.ann;
const bo = sample.bo;
const cy: effects.ParticipantId = .{ .bytes = @splat(0xc7) };
const asked = sample.asked;
const began = sample.began;
const said = sample.said;
const some_node = sample.some_node;
const thoughtful = sample.thoughtful;

fn messages(arena: Allocator, quirks: effects.format.Quirks, request: Generate) Allocator.Error![]const Message {
    return (try write(arena, quirks, request)).messages;
}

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
    try testing.expectEqual(12 + message_cost, Common.cost(bo, aside).tokens);
}

test "a turn costs its text and what a message takes, and nothing when a call carries none of it" {
    try testing.expectEqual(effects.format.Cost{ .tokens = 2 + message_cost, .exact = false }, Common.cost(bo, said(ann, "Hello.")));
    try testing.expectEqual(effects.format.Cost{ .tokens = 3 + message_cost, .exact = false }, Common.cost(bo, said(ann, "Hello!!")));
    try testing.expectEqual(effects.format.Cost{ .tokens = 5 + message_cost, .exact = false }, Common.cost(bo, thoughtful));
    try testing.expectEqual(effects.format.Cost{ .tokens = 0, .exact = false }, Common.cost(bo, said(ann, "")));

    // The two texts take 26 bytes, and the line between them two.
    try testing.expectEqual(effects.format.Cost{ .tokens = 10 + message_cost, .exact = false }, Common.cost(ann, thoughtful));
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

    try testing.expectEqual(effects.format.Cost{ .tokens = most, .exact = false }, measure.added(.{}));
    try testing.expectEqual(17 + message_cost, measure.added(.{}).tokens);

    // The words of a prompt stand in the place of the format's own, and
    // the longest counts.
    const long: [60]u8 = @splat('a');

    const phrases = [_]effects.Phrases{
        .{ .begin = &long },
        .{ .@"continue" = &long, .next = long[1..] },
        .{ .begin = "a", .@"continue" = "a", .next = &long },
    };

    for (phrases) |own| try testing.expectEqual(20 + message_cost, measure.added(own).tokens);

    try testing.expectEqual(1 + message_cost, measure.added(.{ .begin = "a", .@"continue" = "ab", .next = "abc" }).tokens);

    // Beside one of them the others are the format's.
    try testing.expectEqual(17 + message_cost, measure.added(.{ .next = "a" }).tokens);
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
    for ([_][]const u8{ "\u{200b}", "\u{feff}", "\u{180e}", "\xff", " a " }) |text| try testing.expect(!effects.blank(text));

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
    const apart = try messages(arena.allocator(), .{ .prefill = true }, asked(bo, &.{ trailed, said(ann, "Well?"), began(bo, "Found"), said(bo, " it.") }));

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

test "a reply in many pieces takes memory by what they hold together" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const spaces: [32]effects.Part = @splat(.{ .visibility = .all, .content = .{ .text = " " } });

    var turns: [502]Turn = @splat(.{ .node = some_node, .author = bo, .name = "Bo", .incomplete = true, .parts = &spaces });

    turns[0] = began(bo, "Let me look.");
    turns[turns.len - 1] = said(bo, "Here.");

    const made = try messages(arena.allocator(), .{}, asked(bo, &turns));

    try testing.expectEqual("Let me look.Here.".len + (turns.len - 2) * spaces.len, made[0].texts[0].len);

    // Sixteen thousand pieces, each of which is pointed to and copied once.
    try testing.expect(arena.queryCapacity() < 2 << 20);
}

/// What a request holds beside its history.
const Around = struct {
    head: []const effects.Rendered = &.{},
    tail: []const effects.Placed = &.{},
    phrases: effects.Phrases = .{},
};

fn around(beside: Around, turns: []const Turn) Generate {
    var request = asked(bo, turns);

    request.head = beside.head;
    request.tail = beside.tail;
    request.phrases = beside.phrases;

    return request;
}

/// Messages written as `S`, `O`, and `I`, for the speaker, another, and a
/// system text, each with its texts.
fn expectWritten(expected: []const []const u8, made: []const Message) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const told = try arena.allocator().alloc([]const u8, made.len);

    for (made, told) |message, *one| {
        const letter = switch (message.role) {
            .speaker => "S",
            .other => "O",
            .system => "I",
        };

        one.* = try arena.allocator().print("{s}: {s}", .{ letter, try std.mem.join(arena.allocator(), " | ", message.texts) });
    }

    try testing.expectEqualStrings(try std.mem.join(arena.allocator(), "\n", expected), try std.mem.join(arena.allocator(), "\n", told));
}

test "the system texts that begin the head are the system text, and what follows them stands among the messages" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const beside: Around = .{ .head = &.{
        .{ .role = .system, .text = "One." },
        .{ .role = .system, .text = "Two." },
        .{ .role = .user, .text = "Three?" },
        .{ .role = .assistant, .text = "Four." },
        .{ .role = .system, .text = "Five." },
    } };

    const turns = [_]Turn{ said(ann, "Hello."), said(bo, "Yes?"), said(ann, "You are early.") };
    const plain = try write(arena.allocator(), .{}, around(beside, &turns));
    const inside = try write(arena.allocator(), .{ .system_inside = true }, around(beside, &turns));

    for ([_]Written{ plain, inside }) |written| try testing.expectEqualStrings("One.\n\nTwo.", written.system.?);

    try expectWritten(&.{ "O: Three?", "S: Four.", "O: Five. | Hello.", "S: Yes?", "O: You are early." }, plain.messages);
    try expectWritten(&.{ "O: Three?", "S: Four.", "I: Five.", "O: Hello.", "S: Yes?", "O: You are early." }, inside.messages);

    // A head that begins with another role has no system text, and neither
    // has an empty one.
    for ([_][]const effects.Rendered{ beside.head[2..], &.{} }) |head| {
        try testing.expectEqual(null, (try write(arena.allocator(), .{}, around(.{ .head = head }, &turns))).system);
    }
}

test "a text of the tail stands before as many turns as its depth says, or before the first" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const beside: Around = .{ .tail = &.{
        .{ .depth = 9, .role = .user, .text = "nine" },
        .{ .depth = 4, .role = .user, .text = "four" },
        .{ .depth = 2, .role = .system, .text = "two" },
        .{ .depth = 1, .role = .assistant, .text = "one" },
        .{ .depth = 1, .role = .user, .text = "one more" },
        .{ .depth = 0, .role = .system, .text = "none" },
    } };

    const turns = [_]Turn{ said(ann, "a"), said(bo, "b"), said(cy, "c"), said(ann, "d") };

    try expectWritten(&.{
        "O: nine | four | a",
        "S: b",
        "O: two | c",
        "S: one",
        "O: one more | d | none",
    }, try messages(arena.allocator(), .{}, around(beside, &turns)));

    try expectWritten(&.{
        "O: nine | four | a",
        "S: b",
        "I: two",
        "O: c",
        "S: one",
        "O: one more | d",
        "I: none",
    }, try messages(arena.allocator(), .{ .system_inside = true }, around(beside, &turns)));

    // A turn that says nothing is none, and a reply with what goes on in
    // it is one, whose texts nothing parts.
    const cut = began(bo, "b1");

    const more: Turn = .{ .node = some_node, .author = bo, .name = "Bo", .parts = &.{
        .{ .visibility = .all, .content = .{ .text = "b2" } },
        .{ .visibility = .{ .only = &.{bo} }, .content = .{ .text = "a thought" } },
        .{ .visibility = .all, .content = .{ .text = "b3" } },
    } };

    const long = [_]Turn{ said(ann, "a"), cut, silent, more, said(ann, " "), said(ann, "c") };
    const one: Around = .{ .tail = &.{ .{ .depth = 2, .role = .user, .text = "two" }, .{ .depth = 1, .role = .user, .text = "one" } } };

    try expectWritten(&.{ "O: a | two", "S: b1b2 | b3", "O: one | c" }, try messages(arena.allocator(), .{}, around(one, &long)));
}

test "a request that goes on in a reply cut short has the tail before that reply, and begins no other" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const beside: Around = .{ .tail = &.{
        .{ .depth = 1, .role = .user, .text = "one" },
        .{ .depth = 0, .role = .user, .text = "none" },
        .{ .depth = 0, .role = .assistant, .text = "begins" },
    } };

    const cut = [_]Turn{ said(ann, "a"), began(bo, "b "), said(bo, "c "), silent };

    // The reply goes on in the last of its turns, which is cut as well.
    var twice = cut;

    twice[2].incomplete = true;

    try expectWritten(&.{ "O: a | one | none", "S: b c ", "O: " ++ continuing }, try messages(arena.allocator(), .{}, around(beside, &twice)));

    const resumed = try write(arena.allocator(), .{ .prefill = true }, around(beside, &twice));

    try expectWritten(&.{ "O: a | one | none", "S: b c" }, resumed.messages);
    try testing.expectEqual(some_node, resumed.resumes);

    // One that came to its end is followed by the tail, and then by the
    // words that ask for more.
    try expectWritten(&.{ "O: a | one", "S: b c ", "O: none | " ++ closing }, try messages(arena.allocator(), .{}, around(beside, &cut)));
}

test "what the speaker is to say at the very end begins a reply, where the endpoint goes on in one" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const begins: Around = .{ .tail = &.{
        .{ .depth = 1, .role = .assistant, .text = "said before" },
        .{ .depth = 0, .role = .assistant, .text = "not last" },
        .{ .depth = 0, .role = .user, .text = "a note" },
        .{ .depth = 0, .role = .assistant, .text = "Bo smiles. " },
        .{ .depth = 0, .role = .assistant, .text = "Bo: \n" },
    } };

    const heard = [_]Turn{said(ann, "a")};
    const spoken = [_]Turn{ said(ann, "a"), said(bo, "b") };

    try expectWritten(&.{ "S: said before", "O: a", "S: not last", "O: a note" }, try messages(arena.allocator(), .{}, around(begins, &heard)));

    const open = try write(arena.allocator(), .{ .prefill = true }, around(begins, &heard));

    try expectWritten(&.{ "S: said before", "O: a", "S: not last", "O: a note", "S: Bo smiles.  | Bo:" }, open.messages);
    try testing.expectEqual(null, open.resumes);

    // The words that ask for the next message stand before it.
    try expectWritten(&.{ "O: a", "S: said before | b | not last", "O: a note | " ++ closing, "S: Bo smiles.  | Bo:" }, try messages(arena.allocator(), .{ .prefill = true }, around(begins, &spoken)));
}

test "the words of a prompt stand in the place of the format's own" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const own: Around = .{
        .tail = &.{ .{ .depth = 1, .role = .user, .text = "before" }, .{ .depth = 0, .role = .user, .text = "after" } },
        .phrases = .{ .begin = "Go.", .@"continue" = "Go on.", .next = "Again." },
    };

    // What opens a request stands where its history would.
    try expectWritten(&.{"O: before | Go. | after"}, try messages(arena.allocator(), .{}, around(own, &.{})));
    try expectWritten(&.{ "O: before", "S: b", "O: after | Again." }, try messages(arena.allocator(), .{}, around(own, &.{said(bo, "b")})));
    try expectWritten(&.{ "O: before | after", "S: b", "O: Go on." }, try messages(arena.allocator(), .{}, around(own, &.{began(bo, "b")})));
}

test "a label stands before the first text of a turn, and not where a turn goes on in another" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var first = began(cy, "Good mor");
    var rest = thoughtful;
    var blank = said(ann, " ");

    first.label = "Cy: ";
    rest.author = cy;
    rest.label = "Cy: ";
    blank.label = "Ann: ";

    // To Bo a thought of Cy is no thought of its own.
    try expectWritten(&.{"O: Cy: Good morShe is early. | Good morning."}, try messages(arena.allocator(), .{}, asked(bo, &.{ first, rest, blank })));
    try expectWritten(&.{"O: Cy: She is early. | Good morning."}, try messages(arena.allocator(), .{}, asked(bo, &.{rest})));

    // It counts with its turn, and a blank turn has none.
    try testing.expectEqual(4 + message_cost, Common.cost(bo, first).tokens);
    try testing.expectEqual(1, Common.cost(bo, blank).tokens);
}

test "whatever a request holds, each text is sent once, in order, and no reply is torn apart" {
    // The same requests at every run.
    var random_state: std.Random.DefaultPrng = .init(7);

    const random = random_state.random();

    for (0..3000) |round| {
        errdefer std.debug.print("round {d}\n", .{round});

        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();

        const arena = arena_state.allocator();
        const authors = [_]effects.ParticipantId{ ann, bo, cy };

        // Every text has a mark of its own, which nothing else holds.
        const turns = try arena.alloc(Turn, random.uintAtMost(usize, 6));

        for (turns, 0..) |*turn, index| {
            const parts = try arena.alloc(effects.Part, random.intRangeAtMost(usize, 1, 3));

            turn.* = .{
                .node = .{ .bytes = @splat(@intCast(index)) },
                .author = authors[random.uintLessThan(usize, authors.len)],
                .name = "",
                .label = if (random.boolean()) "L: " else "",
                .incomplete = random.boolean(),
                .resumes = if (index != 0 and random.boolean()) .{ .bytes = @splat(@intCast(index - 1)) } else null,
                .parts = parts,
            };

            for (parts, 0..) |*part, number| part.* = .{
                .visibility = if (random.uintLessThan(u8, 4) == 0) .{ .only = try arena.dupe(effects.ParticipantId, &.{turn.author}) } else .all,
                .content = .{ .text = if (random.uintLessThan(u8, 4) == 0) " \n" else try arena.print("<{d}.{d}> ", .{ index, number }) },
            };
        }

        const head = try arena.alloc(effects.Rendered, random.uintAtMost(usize, 3));
        const tail = try arena.alloc(effects.Placed, random.uintAtMost(usize, 4));

        // What marks a text of the head and one of the tail, a letter each
        // that no text of a turn holds.
        const letters = [_]u8{ 'h', 't' };

        for (head, 0..) |*text, index| text.* = .{ .role = random.enumValue(effects.Role), .text = try arena.print("<{c}{d}>", .{ letters[0], index }) };

        // More than there are turns, so that a text may stand before them all.
        var depth: u32 = 8;

        for (tail, 0..) |*text, index| {
            depth -= random.uintAtMost(u32, depth);
            text.* = .{ .depth = depth, .role = random.enumValue(effects.Role), .text = try arena.print("<{c}{d}>", .{ letters[1], index }) };
        }

        const quirks: effects.format.Quirks = .{ .prefill = random.boolean(), .system_inside = random.boolean() };
        const written = try write(arena, quirks, around(.{ .head = head, .tail = tail }, turns));

        var sent: std.ArrayList(u8) = .empty;

        if (written.system) |system| try sent.appendSlice(arena, system);

        for (written.messages, 0..) |message, index| {
            try testing.expect(message.texts.len != 0);
            try testing.expect(index == 0 or written.messages[index - 1].role != message.role);
            try testing.expect(message.role != .system or quirks.system_inside);

            for (message.texts) |text| {
                try testing.expect(!effects.blank(text));
                try sent.appendSlice(arena, text);
            }
        }

        // What begins a reply may be left out, and everything else is said.
        const begins: usize = for (0..tail.len) |back| {
            const text = tail[tail.len - 1 - back];

            if (text.role != .assistant or text.depth != 0) break tail.len - back;
        } else 0;

        for (head) |text| try testing.expectEqual(1, std.mem.count(u8, sent.items, text.text));
        for (tail[0..begins]) |text| try testing.expectEqual(1, std.mem.count(u8, sent.items, text.text));

        const begun = begins != tail.len and std.mem.count(u8, sent.items, tail[begins].text) == 1;

        for (tail[begins..]) |text| try testing.expectEqual(@intFromBool(begun), std.mem.count(u8, sent.items, text.text));

        // A request ends with a reply only for an endpoint that goes on in
        // it: one cut short, or one that a prompt begins.
        const last = written.messages[written.messages.len - 1];

        try testing.expectEqual(quirks.prefill and (written.resumes != null or begun), last.role == .speaker);
        try testing.expect(!(begun and written.resumes != null));

        // The texts of the turns are in their order, and no text of a
        // definition stands inside a turn or between a reply cut short and
        // the turn that goes on in it.
        var from: usize = 0;
        var before: ?Turn = null;

        for (turns, 0..) |turn, index| {
            for (turn.parts, 0..) |part, number| {
                const text = carried(bo, turn, part) orelse continue;

                if (effects.blank(text)) continue;

                const mark = try arena.print("<{d}.{d}>", .{ index, number });
                const at = std.mem.findPos(u8, sent.items, from, mark) orelse return error.TestExpectedEqual;

                if (before) |spoke| {
                    const one = spoke.node.eql(turn.node) or (spoke.incomplete and spoke.author.eql(turn.author));

                    if (one) try testing.expectEqual(null, std.mem.findAny(u8, sent.items[from..at], &letters));
                }

                from = at + mark.len;
                before = turn;
            }
        }

        // The words of the format are at most one message.
        var words: usize = 0;

        inline for (comptime std.enums.values(Phrase)) |phrase| words += std.mem.count(u8, sent.items, wordsOf(.{}, phrase));

        try testing.expect(words <= 1);
    }
}

test "a parameter in thousandths is written as its fraction" {
    const cases = [_]struct { ?i64, []const u8 }{
        .{ 700, "0.7" },
        .{ 1000, "1" },
        .{ 1, "0.001" },
        .{ 1050, "1.05" },
        .{ 0, "0" },
        .{ -1500, "-1.5" },
        .{ std.math.maxInt(u32), "4294967.295" },
        .{ null, "null" },
    };

    for (cases) |case| {
        const thousandths, const expected = case;

        try testing.expectFmt(expected, "{f}", .{std.json.fmt(fraction(thousandths), .{})});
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
    try testing.expectEqual(20 + message_cost, dense.measure.added(.{}).tokens);
    try testing.expectEqual(effects.format.Cost{ .tokens = 3 + message_cost, .exact = false }, dense.measure.text("Hello."));

    try testing.expectEqual(std.math.maxInt(u32), Common.estimate(std.math.maxInt(u64)));
    try testing.expectEqual(std.math.maxInt(u32), dense.estimate(std.math.maxInt(u64)));
}
