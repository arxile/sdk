// SPDX-License-Identifier: MPL-2.0

//! What a request holds beside its history: the texts of the definitions
//! that its speaker and the humans are bound to, in the order of a prompt.
//! Those before the history are its head, which nothing changes from one
//! request to the next but a definition. Those after it are its tail, which
//! each request writes anew.

const std = @import("std");
const effects = @import("effects");
const protocol = @import("protocol");

const macro = @import("macro.zig");
const window = @import("window.zig");

const Allocator = std.mem.Allocator;
const DefinitionId = protocol.id.DefinitionId;
const Moment = protocol.model.Moment;
const Placed = definition.Placed;
const Prompt = definition.Prompt;
const Rendered = definition.Rendered;
const Role = definition.Role;
const Scope = macro.Scope;
const Way = Prompt.Text.Way;
const definition = protocol.definition;

pub fn Held(comptime T: type) type {
    return struct {
        definition: DefinitionId,
        body: *const T,
    };
}

/// The definitions of a generation. One that the speaker is not bound to is
/// null.
pub const Sources = struct {
    card: ?Held(definition.Card) = null,
    parameters: ?Held(definition.Parameters) = null,
    prompt: ?Held(Prompt) = null,
    personas: []const Persona = &.{},

    pub const Persona = struct {
        definition: DefinitionId,
        /// The human whose it is.
        user: []const u8,
        body: *const definition.Persona,
    };
};

pub const Given = struct {
    sources: Sources,
    names: macro.Names,
    /// Each human by itself.
    humans: []const []const u8,
    /// What the head and the tail are rendered in. The seed of the first
    /// is that of what is chosen once.
    head: Moment,
    tail: Moment,
    /// How deep a text may stand among the messages; a deeper one stands
    /// there.
    depth: u32,
    /// The bytes that all texts may come to.
    len: usize,
};

const Piece = struct {
    role: Role,
    text: []const u8,
    stay: Stay,
    /// Where it stands in the tail. The head is in its order already.
    depth: u32 = 0,
    /// Behind what stands at this depth by its own word.
    behind: bool = false,
    order: i64 = 0,

    /// How long it is in the requests of a path.
    const Stay = enum { always, until_cut };

    fn before(_: void, a: Piece, b: Piece) bool {
        if (a.depth != b.depth) return a.depth > b.depth;
        if (a.behind != b.behind) return b.behind;

        return a.order < b.order;
    }
};

pub const Composition = struct {
    head: []const Piece = &.{},
    tail: []const Piece = &.{},
    phrases: Prompt.Phrases = .{},
    parameters: definition.Parameters = .{},

    /// The same without what leaves at the first cut.
    pub fn lean(composition: Composition, arena: Allocator) Allocator.Error!Composition {
        var made = composition;

        made.head = try staying(arena, composition.head);
        made.tail = try staying(arena, composition.tail);

        return made;
    }

    fn staying(arena: Allocator, pieces: []const Piece) Allocator.Error![]const Piece {
        var list: std.ArrayList(Piece) = .empty;

        for (pieces) |piece| {
            if (piece.stay == .always) try list.append(arena, piece);
        }

        return list.items;
    }

    pub fn headOf(composition: Composition, arena: Allocator) Allocator.Error![]const Rendered {
        const list = try arena.alloc(Rendered, composition.head.len);

        for (composition.head, list) |piece, *text| text.* = .{ .role = piece.role, .text = piece.text };

        return list;
    }

    pub fn tailOf(composition: Composition, arena: Allocator) Allocator.Error![]const Placed {
        const list = try arena.alloc(Placed, composition.tail.len);

        for (composition.tail, list) |piece, *text| text.* = .{ .depth = piece.depth, .role = piece.role, .text = piece.text };

        return list;
    }

    /// What the texts take, by the measure of a format.
    pub fn beside(composition: Composition, measure: effects.format.Measure) window.Beside {
        return .{
            .head = zone(composition.head, measure),
            .tail = zone(composition.tail, measure),
            .added = measure.added(composition.phrases),
        };
    }

    fn zone(pieces: []const Piece, measure: effects.format.Measure) window.Zone {
        var made: window.Zone = .{};

        for (pieces) |piece| {
            const cost = measure.text(piece.text);

            made.tokens += cost.tokens;
            made.leaving += if (piece.stay == .until_cut) cost.tokens else 0;
            made.exact = made.exact and cost.exact;
        }

        return made;
    }
};

/// The parts of a request without a prompt: every slot.
const standard: []const Prompt.Part = &.{
    .{ .what = .{ .slot = .lore_before } },
    .{ .what = .{ .slot = .persona } },
    .{ .what = .{ .slot = .description } },
    .{ .what = .{ .slot = .personality } },
    .{ .what = .{ .slot = .scenario } },
    .{ .what = .{ .slot = .lore_after } },
    .{ .what = .{ .slot = .examples } },
    .{ .what = .{ .slot = .history } },
};

/// Composes what stands beside the history. It lives in `arena` and in the
/// bodies.
pub fn compose(arena: Allocator, given: Given) macro.Error!Composition {
    const personas = try arena.alloc(macro.Members.Persona, given.sources.personas.len);

    for (given.sources.personas, personas) |persona, *said| {
        said.* = .{ .definition = persona.definition, .user = persona.user, .text = persona.body.description orelse "" };
    }

    const members: macro.Members = .{
        .card = if (given.sources.card) |card| .{ .definition = card.definition, .card = card.body } else null,
        .personas = personas,
    };

    var composer: Composer = .{ .arena = arena, .given = given, .members = &members, .left = given.len };

    try composer.parts(if (given.sources.prompt) |prompt| prompt.body.parts else standard);

    return .{
        .head = composer.head.items,
        .tail = composer.tail.items,
        .phrases = try composer.phrases(),
        .parameters = try composer.parameters(),
    };
}

/// Where a text goes.
const Spot = union(enum) {
    head,
    /// After the last message.
    behind,
    among: struct { depth: u32, order: i64 },
};

const Composer = struct {
    arena: Allocator,
    given: Given,
    members: *const macro.Members,
    /// The bytes that the texts still may take.
    left: usize,
    head: std.ArrayList(Piece) = .empty,
    tail: std.ArrayList(Piece) = .empty,

    fn parts(c: *Composer, list: []const Prompt.Part) macro.Error!void {
        var asked: std.EnumSet(Way) = .empty;
        var placed: std.EnumSet(Way) = .empty;
        var filled: std.EnumSet(Prompt.Slot) = .empty;

        for (list) |part| switch (part.what) {
            .text => |text| if (text.gives_way) |way| asked.insert(way),
            .slot => {},
        };

        if (!asked.contains(.before)) try c.instruct(.head, .system, .before, "");

        for (list, 0..) |*part, number| {
            if (!part.enabled) continue;

            const spot: Spot = if (part.depth) |depth|
                .{ .among = .{ .depth = depth, .order = part.order orelse 0 } }
            else if (filled.contains(.history)) .behind else .head;

            switch (part.what) {
                .text => |text| {
                    const prompt = c.given.sources.prompt.?;
                    const scope = c.naming(spot, prompt.definition, try c.element(&part.id, number));

                    if (text.gives_way) |way| {
                        if (c.instruction(way) != null) {
                            if (placed.contains(way)) continue;

                            placed.insert(way);

                            try c.instruct(spot, text.role, way, try c.render(scope, text.text));

                            continue;
                        }
                    }

                    try c.put(spot, text.role, try c.render(scope, text.text), .always);
                },
                .slot => |slot| {
                    if (filled.contains(slot)) continue;

                    filled.insert(slot);

                    try c.fill(spot, slot);
                },
            }
        }

        if (c.given.sources.card) |card| {
            if (card.body.note) |note| {
                const said = try c.render(c.told(.behind, card.definition, "note"), note.text);

                try c.put(.{ .among = .{ .depth = note.depth, .order = 0 } }, note.role, said, .always);
            }
        }

        std.mem.sort(Piece, c.tail.items, {}, Piece.before);

        if (!asked.contains(.after)) try c.close();
    }

    /// Writes the instruction that closes the tail. What the speaker is to
    /// say at the very end still ends it.
    fn close(c: *Composer) macro.Error!void {
        var end = c.tail.items.len;

        while (end != 0 and c.tail.items[end - 1].depth == 0 and c.tail.items[end - 1].role == .assistant) end -= 1;

        const count = c.tail.items.len;

        try c.instruct(.behind, .system, .after, "");

        std.mem.rotate(Piece, c.tail.items[end..], count - end);
    }

    fn fill(c: *Composer, spot: Spot, slot: Prompt.Slot) macro.Error!void {
        const card = c.given.sources.card;

        switch (slot) {
            // The history stands between the head and the tail, and lore has
            // nothing to say yet.
            .history, .lore_after, .lore_before => {},
            .persona => for (c.members.personas) |persona| {
                var scope = c.told(spot, persona.definition, "description");

                scope.names.user = persona.user;

                // Several humans may have one persona.
                try c.put(spot, .system, try macro.renderAgain(c.arena, scope, persona.text, &c.left), .always);
            },
            .examples => for (if (card) |held| held.body.examples else &.{}, 0..) |*example, number| {
                const scope = c.told(spot, card.?.definition, try c.element(&example.id, number));

                try c.put(spot, .system, try c.render(scope, example.text), .until_cut);
            },
            inline .description, .personality, .scenario => |member| if (card) |held| {
                const text = @field(held.body, @tagName(member)) orelse return;

                try c.put(spot, .system, try c.render(c.told(spot, held.definition, @tagName(member)), text), .always);
            },
        }
    }

    /// Writes an instruction of the card, where it has one, in the place of
    /// `original`.
    fn instruct(c: *Composer, spot: Spot, role: Role, way: Way, original: []const u8) macro.Error!void {
        const text = c.instruction(way) orelse return;

        var scope = c.told(spot, c.given.sources.card.?.definition, @tagName(way));

        scope.original = original;

        try c.put(spot, role, try c.render(scope, text), .always);
    }

    /// Null for one that the card leaves blank as well.
    fn instruction(c: *const Composer, way: Way) ?[]const u8 {
        const card = c.given.sources.card orelse return null;

        const text = switch (way) {
            .after => card.body.instructions.after,
            .before => card.body.instructions.before,
        } orelse return null;

        return if (protocol.model.blank(text)) null else text;
    }

    /// A text that is read once, with its macros replaced.
    fn render(c: *Composer, scope: Scope, text: []const u8) macro.Error![]const u8 {
        return macro.render(c.arena, scope, text, &c.left);
    }

    /// Adds what a text came to, unless it is blank.
    fn put(c: *Composer, spot: Spot, role: Role, said: []const u8, stay: Piece.Stay) Allocator.Error!void {
        if (protocol.model.blank(said)) return;

        const piece: Piece = .{ .role = role, .text = said, .stay = stay };

        switch (spot) {
            .head => try c.head.append(c.arena, piece),
            .behind => {
                var last = piece;

                last.behind = true;

                try c.tail.append(c.arena, last);
            },
            .among => |place| {
                var inner = piece;

                inner.depth = @min(place.depth, c.given.depth);
                inner.order = place.order;

                try c.tail.append(c.arena, inner);
            },
        }
    }

    /// The scope of a text that a card or a persona holds at `place`.
    fn told(c: *const Composer, spot: Spot, held: DefinitionId, place: []const u8) Scope {
        return .{
            .moment = if (spot == .head) c.given.head else c.given.tail,
            .settled = c.given.head.seed,
            .place = .{ .definition = held, .element = place },
            .names = c.given.names,
        };
    }

    /// The scope of a text of a prompt, which may name what the others say.
    fn naming(c: *const Composer, spot: Spot, held: DefinitionId, place: []const u8) Scope {
        var scope = c.told(spot, held, place);

        scope.members = c.members;

        return scope;
    }

    /// What tells an element from the others of its definition: its id, or
    /// its number where it has none.
    fn element(c: *const Composer, id: *const ?protocol.id.ElementId, number: usize) Allocator.Error![]const u8 {
        return if (id.*) |*known| &known.bytes else c.arena.print("{d}", .{number});
    }

    fn phrases(c: *Composer) macro.Error!Prompt.Phrases {
        const prompt = c.given.sources.prompt orelse return .{};

        var made: Prompt.Phrases = .{};

        inline for (@typeInfo(Prompt.Phrases).@"struct".field_names) |name| {
            if (@field(prompt.body.phrases, name)) |phrase| {
                const said = try c.render(c.naming(.behind, prompt.definition, name), phrase);

                if (!protocol.model.blank(said)) @field(made, name) = said;
            }
        }

        return made;
    }

    /// The parameters, with what ends a reply written once for each human:
    /// the names of several would stand in no reply.
    fn parameters(c: *Composer) macro.Error!definition.Parameters {
        const held = c.given.sources.parameters orelse return .{};
        const humans: []const []const u8 = if (c.given.humans.len == 0) &.{c.given.names.user} else c.given.humans;

        // In the order in which they were first said.
        var stops: std.array_hash_map.String(void) = .empty;

        for (held.body.stop, 0..) |stop, number| {
            var scope = c.naming(.behind, held.definition, try c.arena.print("{d}", .{number}));

            for (humans) |human| {
                scope.names.user = human;

                const said = try macro.renderAgain(c.arena, scope, stop, &c.left);

                if (said.len != 0) try stops.put(c.arena, said, {});
            }
        }

        var made = held.body.*;

        made.stop = stops.keys();

        return made;
    }
};

const testing = std.testing;

const bo: DefinitionId = .{ .bytes = @splat(0xb0) };
const arrangement: DefinitionId = .{ .bytes = @splat(0xa0) };
const choices: DefinitionId = .{ .bytes = @splat(0xc0) };

/// Bo, who speaks to Ann. The tree began at noon, and the request is of
/// three.
const scene: Given = .{
    .sources = .{},
    .names = .{ .char = "Bo", .user = "Ann", .group = "Bo", .others = "Ann" },
    .humans = &.{"Ann"},
    .head = .{ .time = 12 * std.time.ms_per_hour, .offset = 0, .seed = 1 },
    .tail = .{ .time = 15 * std.time.ms_per_hour, .offset = 0, .seed = 2 },
    .depth = 8,
    .len = 1 << 12,
};

const Bench = struct {
    arena: std.heap.ArenaAllocator = .init(testing.allocator),

    fn deinit(bench: *Bench) void {
        bench.arena.deinit();
    }

    fn composed(bench: *Bench, given: Given) macro.Error!Composition {
        return compose(bench.arena.allocator(), given);
    }

    /// Expects the texts of the head and of the tail, a line for each: the
    /// role by its first letter, and in the tail the depth before it.
    fn expect(bench: *Bench, given: Given, head: []const []const u8, tail: []const []const u8) !void {
        const arena = bench.arena.allocator();
        const composition = try bench.composed(given);

        var told: std.ArrayList([]const u8) = .empty;

        for (try composition.headOf(arena)) |text| try told.append(arena, try arena.print("{c} {s}", .{ @tagName(text.role)[0], text.text }));

        try told.append(arena, "--");

        for (try composition.tailOf(arena)) |text| try told.append(arena, try arena.print("{d}{c} {s}", .{ text.depth, @tagName(text.role)[0], text.text }));

        const expected = try std.mem.concat(arena, []const u8, &.{ head, &.{"--"}, tail });

        try testing.expectEqualStrings(try std.mem.join(arena, "\n", expected), try std.mem.join(arena, "\n", told.items));
    }
};

fn saying(comptime said: []const u8) Prompt.Part {
    return .{ .what = .{ .text = .{ .text = said } } };
}

fn filling(comptime slot: Prompt.Slot) Prompt.Part {
    return .{ .what = .{ .slot = slot } };
}

/// The scene with a card and a prompt, either of which may be left out.
fn with(card: ?*const definition.Card, prompt: ?*const Prompt) Given {
    var given = scene;

    if (card) |body| given.sources.card = .{ .definition = bo, .body = body };
    if (prompt) |body| given.sources.prompt = .{ .definition = arrangement, .body = body };

    return given;
}

const tall: definition.Card = .{
    .description = "{{char}} is tall.",
    .personality = "Calm.",
    .scenario = "It rains on {{user}}.",
    .examples = &.{ .{ .text = "{{char}}: Hm." }, .{ .text = "{{char}}: Yes?" } },
};

test "without a prompt a request has every slot in its place, and no other words" {
    var bench: Bench = .{};
    defer bench.deinit();

    var given = with(&tall, null);

    const early: definition.Persona = .{ .description = "{{user}} is early." };
    const none: definition.Persona = .{};

    given.sources.personas = &.{
        .{ .definition = .{ .bytes = @splat(1) }, .user = "Ann", .body = &early },
        .{ .definition = .{ .bytes = @splat(2) }, .user = "Dan", .body = &early },
        .{ .definition = .{ .bytes = @splat(3) }, .user = "Eve", .body = &none },
    };

    try bench.expect(given, &.{
        "s Ann is early.",
        "s Dan is early.",
        "s Bo is tall.",
        "s Calm.",
        "s It rains on Ann.",
        "s Bo: Hm.",
        "s Bo: Yes?",
    }, &.{});

    try bench.expect(scene, &.{}, &.{});
}

test "a prompt says what stands where, and what is off or blank stands nowhere" {
    var bench: Bench = .{};
    defer bench.deinit();

    var off = saying("Off.");
    var asked = saying("Go on, {{char}}.");

    off.enabled = false;
    asked.what.text.role = .user;

    const prompt: Prompt = .{ .parts = &.{
        saying("Write as {{char}}. [{{personality}}]"),
        off,
        filling(.scenario),
        saying(" \n{{// nothing}}"),
        filling(.lore_before),
        filling(.scenario),
        filling(.persona),
        filling(.history),
        asked,
        filling(.description),
        filling(.history),
        saying("Be brief."),
    } };

    try bench.expect(with(&tall, &prompt), &.{ "s Write as Bo. [Calm.]", "s It rains on Ann." }, &.{ "0u Go on, Bo.", "0s Bo is tall.", "0s Be brief." });

    // Without a card its slots are empty, and without the slot the history
    // has all before it.
    try bench.expect(with(null, &prompt), &.{"s Write as Bo. []"}, &.{ "0u Go on, Bo.", "0s Be brief." });
    try bench.expect(with(&tall, &.{ .parts = prompt.parts[8..10] }), &.{ "u Go on, Bo.", "s Bo is tall." }, &.{});
    try bench.expect(with(&tall, &.{}), &.{}, &.{});
}

test "an instruction of a card stands where a part gives way to it, or around all of them" {
    var bench: Bench = .{};
    defer bench.deinit();

    const card: definition.Card = .{ .instructions = .{ .before = "First, {{char}}. {{original}}", .after = "Last. {{original}}" } };

    var main = saying("Write as {{char}}.");
    var again = saying("Again.");
    var end = saying("Be brief.");

    main.what.text.gives_way = .before;
    main.what.text.role = .user;
    again.what.text.gives_way = .before;
    end.what.text.gives_way = .after;

    const asking: Prompt = .{ .parts = &.{ saying("One."), main, again, filling(.history), end, saying("Two.") } };

    try bench.expect(with(&card, &asking), &.{ "s One.", "u First, Bo. Write as Bo." }, &.{ "0s Last. Be brief.", "0s Two." });

    // A card without one leaves the text of the prompt, and a blank one is
    // none.
    const blank: definition.Card = .{ .instructions = .{ .before = " \n" } };

    for ([_]?*const definition.Card{ null, &blank }) |plain| {
        try bench.expect(with(plain, &asking), &.{ "s One.", "u Write as Bo.", "s Again." }, &.{ "0s Be brief.", "0s Two." });
    }

    // Nobody asks, and the original is of nothing.
    try bench.expect(with(&card, &.{ .parts = &.{ saying("One."), filling(.history), saying("Two.") } }), &.{ "s First, Bo. ", "s One." }, &.{ "0s Two.", "0s Last. " });
    try bench.expect(with(&card, null), &.{"s First, Bo. "}, &.{"0s Last. "});

    // A part that is off asks as well, unless another that is on does.
    main.enabled = false;
    end.enabled = false;

    try bench.expect(with(&card, &.{ .parts = &.{ main, filling(.history), end } }), &.{}, &.{});
    try bench.expect(with(&card, &.{ .parts = &.{ main, again, filling(.history), end } }), &.{"s First, Bo. Again."}, &.{});
}

test "what has a depth stands by it, by its order, and by its place in the prompt" {
    var bench: Bench = .{};
    defer bench.deinit();

    const card: definition.Card = .{
        .description = "Tall.",
        .note = .{ .text = "A note of {{char}}.", .depth = 2, .role = .user },
        .instructions = .{ .after = "Last." },
    };

    const deep = struct {
        fn deep(comptime said: []const u8, depth: u32, order: ?i64) Prompt.Part {
            var part = saying(said);

            part.depth = depth;
            part.order = order;

            return part;
        }
    }.deep;

    var begins = saying("Bo:");
    var low = filling(.description);

    begins.what.text.role = .assistant;
    low.depth = 1;

    const prompt: Prompt = .{ .parts = &.{
        deep("two, later", 2, 5),
        deep("two", 2, null),
        deep("two, sooner", 2, -5),
        deep("too deep", std.math.maxInt(u32), null),
        deep("eight", 8, 1),
        low,
        filling(.history),
        saying("behind"),
        begins,
        deep("none", 0, 100),
    } };

    try bench.expect(with(&card, &prompt), &.{}, &.{
        "8s too deep",
        "8s eight",
        "2s two, sooner",
        "2s two",
        "2u A note of Bo.",
        "2s two, later",
        "1s Tall.",
        "0s none",
        "0s behind",
        // What closes the tail stands before what begins the reply.
        "0s Last.",
        "0a Bo:",
    });
}

test "the head is written in the moment of the tree, and the tail in that of the request" {
    var bench: Bench = .{};
    defer bench.deinit();

    const arena = bench.arena.allocator();
    const dice = "{{isotime}} {{roll:1000000}} {{pick:1,2,3,4,5,6,7,8,9}}{{pick:1,2,3,4,5,6,7,8,9}}{{pick:1,2,3,4,5,6,7,8,9}}";
    const card: definition.Card = .{ .description = dice };
    const prompt: Prompt = .{ .parts = &.{ filling(.description), saying(dice), filling(.history), saying("[{{description}}]") } };

    const given = with(&card, &prompt);
    const first = try bench.composed(given);

    try testing.expectStringStartsWith(first.head[0].text, "12:00 ");
    try testing.expectStringStartsWith(first.tail[0].text, "[15:00 ");

    // The same text in another place has chances of its own.
    try testing.expect(!std.mem.eql(u8, first.head[0].text, first.head[1].text));

    var later = given;

    later.tail = .{ .time = 16 * std.time.ms_per_hour, .offset = 0, .seed = 3 };

    const second = try bench.composed(later);

    for (first.head, second.head) |before, after| try testing.expectEqualStrings(before.text, after.text);

    // What is picked is so for good, whichever of the two names it.
    const picked = first.head[0].text[first.head[0].text.len - 3 ..];

    for ([_]Composition{ first, second }) |composition| {
        try testing.expectStringEndsWith(composition.tail[0].text, try arena.print("{s}]", .{picked}));
    }

    try testing.expect(!std.mem.eql(u8, first.tail[0].text, second.tail[0].text));
}

test "the phrases are rendered, and a stop is written for each human and once" {
    var bench: Bench = .{};
    defer bench.deinit();

    const prompt: Prompt = .{ .phrases = .{ .begin = "Begin, {{char}}, at {{isotime}}.", .@"continue" = " {{// nothing}}" } };
    const parameters: definition.Parameters = .{ .temperature = 700, .stop = &.{ "\n{{user}}:", "\n\n", "{{// nothing}}", "\nAnn:", " " } };

    var given = with(&tall, &prompt);

    given.sources.parameters = .{ .definition = choices, .body = &parameters };
    given.humans = &.{ "Ann", "Dan" };
    given.names.user = "Ann, Dan";

    const composition = try bench.composed(given);

    try testing.expectEqualDeep(Prompt.Phrases{ .begin = "Begin, Bo, at 15:00." }, composition.phrases);
    try testing.expectEqualDeep(
        definition.Parameters{ .temperature = 700, .stop = &.{ "\nAnn:", "\nDan:", "\n\n", " " } },
        composition.parameters,
    );

    // Without a human everyone else is spoken to.
    given.humans = &.{};
    given.names.user = "Cy";

    try testing.expectEqualStrings("\nCy:", (try bench.composed(given)).parameters.stop[0]);
}

test "the examples count for themselves, and are gone from a request that has no room for them" {
    var bench: Bench = .{};
    defer bench.deinit();

    const byByte = struct {
        fn count(said: []const u8) effects.format.Cost {
            return .{ .tokens = @intCast(said.len), .exact = false };
        }

        fn added(phrases: Prompt.Phrases) effects.format.Cost {
            const next: []const u8 = phrases.next orelse "";

            return .{ .tokens = @intCast(next.len), .exact = true };
        }
    };

    var low = filling(.examples);

    low.depth = 1;

    const arena = bench.arena.allocator();
    const prompt: Prompt = .{ .parts = &.{ filling(.description), filling(.examples), filling(.history), saying("Go.") }, .phrases = .{ .next = "Again." } };
    const composition = try bench.composed(with(&tall, &prompt));
    const measure: effects.format.Measure = .{ .turn = undefined, .text = byByte.count, .added = byByte.added };

    const beside = composition.beside(measure);

    try testing.expectEqual(window.Beside{
        .head = .{ .tokens = 11 + 7 + 8, .leaving = 7 + 8, .exact = false },
        .tail = .{ .tokens = 3, .leaving = 0, .exact = false },
        .added = .{ .tokens = 6, .exact = true },
    }, beside);

    try testing.expectEqual(3, (try composition.headOf(arena)).len);

    const lean = try (try composition.lean(arena)).headOf(arena);

    try testing.expectEqual(1, lean.len);
    try testing.expectEqualStrings("Bo is tall.", lean[0].text);

    // They leave the tail as well.
    const deep = try bench.composed(with(&tall, &.{ .parts = &.{ low, filling(.history) } }));

    try testing.expectEqual(2, (try deep.tailOf(arena)).len);
    try testing.expectEqual(0, (try deep.lean(arena)).tail.len);
    try testing.expectEqual(window.Zone{}, (try bench.composed(scene)).beside(measure).head);
}

test "texts that come to more than a request may hold are too long, whatever becomes of them" {
    var bench: Bench = .{};
    defer bench.deinit();

    var given = with(&tall, &.{ .parts = &.{ saying("Tall."), filling(.description) } });

    given.len = "Tall.".len + "Bo is tall.".len;

    _ = try bench.composed(given);

    given.len -= 1;

    try testing.expectError(error.TooLong, bench.composed(given));

    // The instruction does not name what it stands in the place of.
    const card: definition.Card = .{ .instructions = .{ .before = "First." } };

    var main = saying("Long.");

    main.what.text.gives_way = .before;

    given = with(&card, &.{ .parts = &.{main} });
    given.len = "Long.".len + "First.".len;

    _ = try bench.composed(given);

    given.len -= 1;

    try testing.expectError(error.TooLong, bench.composed(given));

    // A persona is read for each human that has it, though nothing comes
    // of it.
    const mute: definition.Persona = .{ .description = "{{// a word}}" };

    given = scene;
    given.sources.personas = &.{ .{ .definition = bo, .user = "Ann", .body = &mute }, .{ .definition = bo, .user = "Dan", .body = &mute } };
    given.len = 2 * mute.description.?.len;

    _ = try bench.composed(given);

    given.len -= 1;

    try testing.expectError(error.TooLong, bench.composed(given));
}
