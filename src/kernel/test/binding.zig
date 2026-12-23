// SPDX-License-Identifier: MPL-2.0

//! What the participants of a chat are bound to: who sets it, who learns of
//! it, and what a generation takes from it.

const std = @import("std");
const protocol = @import("protocol");

const kernel_zig = @import("../kernel.zig");
const scenes = @import("scenes.zig");

const Bench = scenes.Bench;
const Body = protocol.event.Body;
const Command = protocol.command.Command;
const ConnectionId = kernel_zig.ConnectionId;
const Failure = protocol.failure.Failure;
const Kind = protocol.definition.Kind;
const Scene = scenes.Scene;
const Unknown = kernel_zig.Answer.Unknown;
const ann_side = scenes.ann_side;
const cy_side = scenes.cy_side;
const model = protocol.model;
const operator = scenes.operator;
const roomy = scenes.roomy;
const testing = std.testing;

const book = named(0x01);
const card = named(0x02);
const persona = named(0x03);

fn named(comptime byte: u8) model.Reference {
    return .{ .definition = .{ .bytes = @splat(byte) }, .version = .{ .bytes = @splat(0x10 + byte) } };
}

/// Tells the kernel of a definition whose versions are the one that
/// `reference` names, which says nothing, and one after it.
fn know(bench: *Bench, kind: Kind, reference: model.Reference) !void {
    try bench.shelve(reference.version, switch (kind) {
        inline else => |known| &@unionInit(protocol.definition.Body, @tagName(known), .{}),
    });

    try bench.kernel.know(reference.definition, kind, &.{
        .{ .id = reference.version, .parent = null, .created = 1, .name = "one" },
        .{ .id = .{ .bytes = @splat(0xaa) }, .parent = reference.version, .created = 2, .name = "two" },
    });
}

/// The binding of a character that has `reference` for its card.
fn playing(reference: model.Reference) model.Binding {
    return .{ .character = .{ .card = reference, .budget = roomy } };
}

test "a binding reaches an operator whole, and a participant as a change that names nothing" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const binding: model.Binding = .{ .human = .{ .persona = persona, .lorebooks = &.{book} } };

    try know(&bench, .persona, persona);
    try know(&bench, .lorebook, book);

    const output = try bench.send(operator, scene.bind(scene.ann, null, binding));
    const seq = output.records[0].seq;

    const whole: Body.ChatBound = .{ .chat = scene.chat, .participant = scene.ann, .binding = binding };
    const bare: Body.ChatBound = .{ .chat = scene.chat, .participant = null, .binding = null };

    try testing.expectEqual(1, output.records.len);
    try testing.expectEqualDeep(whole, output.records[0].body.@"chat.bound");
    try testing.expectEqualDeep(whole, try scenes.first(output, operator, .@"chat.bound"));
    try testing.expectEqualDeep(bare, try scenes.first(output, ann_side, .@"chat.bound"));
    try testing.expectEqualDeep(bare, try scenes.first(output, cy_side, .@"chat.bound"));

    // No receiver misses a number.
    for (output.deliveries) |delivery| try testing.expectEqual(seq, delivery.event.seq);

    // A read shows the same.
    const read: Command = .{ .@"tree.read" = .{ .tree = scene.tree } };

    try testing.expectEqualDeep(
        model.Bound{ .participant = scene.ann, .seq = seq, .binding = binding },
        try scene.bound(&bench, scene.ann),
    );

    try testing.expectEqualDeep(
        model.Chat{ .id = scene.chat, .name = "main", .head = scene.root, .bindings = null },
        (try bench.reply(ann_side, read)).@"tree.read".chats[0],
    );
}

test "a binding is replaced whole, by a client that knows the one it replaces" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);

    try know(&bench, .card, card);

    const first = try scene.bound(&bench, scene.bo);
    const replace = scene.bind(scene.bo, first.seq, playing(card));

    _ = try bench.reply(operator, replace);

    const second = try scene.bound(&bench, scene.bo);

    try testing.expectEqual(first.seq + 2, second.seq);
    try testing.expectEqualDeep(playing(card), second.binding);

    // The same command once more, as after a lost result, and one of a
    // client that knows of no binding.
    for ([_]Command{ replace, scene.bind(scene.bo, null, playing(card)) }) |late| {
        try testing.expectEqualDeep(Failure{ .code = .conflict, .seq = second.seq }, try bench.refusal(operator, late));
    }

    // Ann has none.
    try testing.expectEqualDeep(
        Failure{ .code = .conflict },
        try bench.refusal(operator, scene.bind(scene.ann, second.seq, .{ .human = .{} })),
    );

    // What the binding leaves out is gone with the one before it.
    _ = try bench.reply(operator, scene.bind(scene.bo, second.seq, .{ .character = .{ .budget = roomy } }));

    try testing.expectEqual(null, (try scene.bound(&bench, scene.bo)).binding.character.card);
}

test "a binding that a chat cannot take is refused and leaves the state as it was" {
    var bench: Bench = .initWith(.{ .references = 3 });
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const seq = (try scene.bound(&bench, scene.bo)).seq;
    const gone: model.Reference = .{ .definition = book.definition, .version = card.version };

    try know(&bench, .card, card);
    try know(&bench, .lorebook, book);

    // Two of the three that the chat may name.
    _ = try bench.reply(operator, scene.bind(scene.cy, (try scene.bound(&bench, scene.cy)).seq, .{
        .character = .{ .card = card, .lorebooks = &.{book}, .budget = roomy },
    }));

    const elsewhere: Command = .{ .@"chat.bind" = .{
        .chat = .{ .bytes = @splat(0xee) },
        .participant = scene.bo,
        .expect = seq,
        .binding = playing(card),
    } };

    const cases = [_]struct { ConnectionId, Command, Failure }{
        .{ ann_side, scene.bind(scene.ann, null, .{ .human = .{} }), .{ .code = .forbidden } },
        .{ operator, elsewhere, .{ .code = .not_found } },
        .{ operator, scene.bind(.{ .bytes = @splat(0xee) }, null, .{ .human = .{} }), .{ .code = .not_found } },
        .{ operator, scene.bind(scene.bo, seq, .{ .human = .{} }), .{ .code = .invalid_params } },
        .{ operator, scene.bind(scene.bo, seq, .{ .character = .{ .budget = .{ .window = 8, .reserve = 8 } } }), .{ .code = .invalid_params } },
        .{ operator, scene.bind(scene.ann, null, .{ .human = .{ .lorebooks = &.{ book, gone } } }), .{ .code = .invalid_params } },
        .{ operator, scene.bind(scene.ann, null, .{ .human = .{ .persona = persona, .lorebooks = &.{book} } }), .{ .code = .full } },

        // One that is gone, and a book in the place of a card.
        .{ operator, scene.bind(scene.ann, null, .{ .human = .{ .lorebooks = &.{gone} } }), .{ .code = .not_found, .needs = gone } },
        .{ operator, scene.bind(scene.bo, seq, playing(book)), .{ .code = .invalid_params } },
    };

    for (cases, 0..) |case, index| {
        errdefer std.debug.print("case {d}\n", .{index});

        const connection, const command, const expected = case;
        const before = bench.kernel.fingerprint();
        const output = try bench.send(connection, command);

        try testing.expectEqualDeep(expected, output.answer.?.refused);
        try testing.expectEqual(0, output.deliveries.len);
        try testing.expectEqual(0, output.records.len);
        try testing.expectEqual(before, bench.kernel.fingerprint());
    }

    // The binding that is replaced makes room for the one that comes.
    _ = try bench.reply(operator, scene.bind(scene.cy, (try scene.bound(&bench, scene.cy)).seq, playing(card)));
    _ = try bench.reply(operator, scene.bind(scene.bo, seq, .{ .character = .{ .card = card, .lorebooks = &.{book}, .budget = roomy } }));

    // Under a tighter host the chat holds more than it may. It takes a
    // binding that names no more than the one before, and none that does.
    bench.kernel.limits.references = 1;

    const held = (try scene.bound(&bench, scene.bo)).seq;
    const wider: model.Binding = .{ .character = .{ .card = card, .prompt = card, .lorebooks = &.{book}, .budget = roomy } };

    try testing.expectEqualDeep(Failure{ .code = .full }, try bench.refusal(operator, scene.bind(scene.bo, held, wider)));

    _ = try bench.reply(operator, scene.bind(scene.bo, held, playing(card)));
}

test "a definition that the state does not know is asked for, and each that a command names in its turn" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const command = scene.bind(scene.ann, null, .{ .human = .{ .persona = persona, .lorebooks = &.{book} } });

    for ([_]struct { Kind, model.Reference }{ .{ .persona, persona }, .{ .lorebook, book } }) |asked| {
        const kind, const reference = asked;

        try testing.expectEqualDeep(
            Unknown{ .definition = reference.definition, .absent = .{ .code = .not_found, .needs = reference } },
            (try bench.send(operator, command)).answer.?.unknown,
        );

        try know(&bench, kind, reference);
    }

    _ = try bench.reply(operator, command);
}

test "a generation is refused while a version that it takes is gone, and asks for none that it does not" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);

    try know(&bench, .card, card);
    try know(&bench, .persona, persona);
    try know(&bench, .lorebook, book);

    _ = try bench.reply(operator, scene.bind(scene.bo, (try scene.bound(&bench, scene.bo)).seq, playing(card)));
    _ = try bench.reply(operator, scene.bind(scene.ann, null, .{ .human = .{ .persona = persona } }));
    _ = try bench.reply(operator, scene.bind(scene.cy, (try scene.bound(&bench, scene.cy)).seq, .{
        .character = .{ .lorebooks = &.{book}, .budget = roomy },
    }));

    // What Cy is bound to is nothing to Bo.
    _ = try bench.reply(operator, .{ .@"definition.delete" = .{ .definition = book.definition } });
    _ = try bench.reply(operator, scene.preview(scene.bo));

    for ([_]model.Reference{ card, persona }) |reference| {
        const unbound: Failure = .{ .code = .unbound, .needs = reference };
        const kind: Kind = if (std.meta.eql(reference, card)) .card else .persona;

        // The version goes, and another of the definition stays.
        _ = try bench.reply(operator, .{ .@"definition.delete" = .{ .definition = reference.definition, .version = reference.version } });

        for ([_]Command{ scene.start(scene.root, scene.bo), scene.preview(scene.bo) }) |command| {
            const before = bench.kernel.fingerprint();

            try testing.expectEqualDeep(unbound, try bench.refusal(operator, command));
            try testing.expectEqual(before, bench.kernel.fingerprint());
        }

        // The definition goes, and the storage would find none.
        _ = try bench.reply(operator, .{ .@"definition.delete" = .{ .definition = reference.definition } });

        for ([_]Command{ scene.start(scene.root, scene.bo), scene.preview(scene.bo) }) |command| {
            try testing.expectEqualDeep(
                Unknown{ .definition = reference.definition, .absent = unbound },
                (try bench.send(operator, command)).answer.?.unknown,
            );
        }

        try know(&bench, kind, reference);
    }

    _ = try scene.generate(&bench, scene.bo);
}

test "a generation that finds a book in the place of its card lacks the card" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);

    try know(&bench, .card, card);

    _ = try bench.reply(operator, scene.bind(scene.bo, (try scene.bound(&bench, scene.bo)).seq, playing(card)));

    // The storage may hold another definition under the id by now.
    bench.kernel.forget(card.definition);

    try know(&bench, .lorebook, card);

    try testing.expectEqualDeep(
        Failure{ .code = .unbound, .needs = card },
        try bench.refusal(operator, scene.start(scene.root, scene.bo)),
    );
}

test "a generation needs a binding of its speaker, and says so after what else is wrong with the command" {
    var bench: Bench = .init();
    defer bench.deinit();

    try bench.connect(operator, .operator);

    const created = (try bench.reply(operator, .{ .@"tree.create" = .{
        .participants = &.{.{ .kind = .character, .name = "Bo" }},
        .chat = "main",
    } })).@"tree.create";

    const chat = created.chat;
    const bo = created.participants[0];
    const root = created.root;

    const start: Command = .{ .@"generation.start" = .{ .chat = chat, .expect = root, .as = bo } };
    const late: Command = .{ .@"generation.start" = .{ .chat = chat, .expect = .{ .bytes = @splat(0xee) }, .as = bo } };

    try testing.expectEqualDeep(Failure{ .code = .unbound }, try bench.refusal(operator, start));
    try testing.expectEqualDeep(Failure{ .code = .unbound }, try bench.refusal(operator, .{ .@"generation.preview" = .{ .chat = chat, .as = bo } }));
    try testing.expectEqualDeep(Failure{ .code = .conflict, .head = root }, try bench.refusal(operator, late));

    bench.kernel.limits.nodes = 1;

    try testing.expectEqualDeep(Failure{ .code = .full }, try bench.refusal(operator, start));

    bench.kernel.limits.nodes = 2;

    _ = try bench.reply(operator, .{ .@"chat.bind" = .{ .chat = chat, .participant = bo, .binding = .{ .character = .{ .budget = roomy } } } });

    const started = try bench.send(operator, start);

    // The reply may take what the budget reserves for it.
    try testing.expectEqual(roomy.reserve, started.effects[0].generate.reply);
}

const prompt = named(0x04);
const parameters = named(0x05);

/// As `know`, for a version that says something. `body` outlives the bench.
fn shelve(bench: *Bench, reference: model.Reference, body: *const protocol.definition.Body) !void {
    try know(bench, body.*, reference);
    try bench.shelve(reference.version, body);
}

/// Binds Bo to all that a character may have but a lorebook, under
/// `budget`, and Ann to a persona.
fn equip(bench: *Bench, scene: Scene, budget: model.Budget) !void {
    _ = try bench.reply(operator, scene.bind(scene.bo, (try scene.bound(bench, scene.bo)).seq, .{ .character = .{
        .card = card,
        .prompt = prompt,
        .parameters = parameters,
        .budget = budget,
    } }));

    _ = try bench.reply(operator, scene.bind(scene.ann, null, .{ .human = .{ .persona = persona } }));
}

const calm: protocol.definition.Body = .{ .card = .{ .nickname = "Bobby", .description = "{{char}} is calm." } };
const early: protocol.definition.Body = .{ .persona = .{ .description = "{{user}} is early." } };
const cold: protocol.definition.Body = .{ .parameters = .{ .temperature = 200, .stop = &.{"\n{{user}}:"} } };

const played: protocol.definition.Body = .{ .prompt = .{
    .parts = &.{
        .{ .what = .{ .text = .{ .text = "At {{isotime}} {{notChar}} hear {{char}}." } } },
        .{ .what = .{ .slot = .description } },
        .{ .what = .{ .slot = .persona } },
        .{ .what = .{ .slot = .history } },
        .{ .what = .{ .text = .{ .text = "It is {{isotime}}, and {{roll:1000000}}.", .role = .user } } },
        .{ .what = .{ .text = .{ .text = "Deep." } }, .depth = 40 },
    },
    .phrases = .{ .next = "Again, {{char}}." },
} };

test "a request holds what its speaker and the humans are bound to, and a preview shows it" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);

    try shelve(&bench, card, &calm);
    try shelve(&bench, persona, &early);
    try shelve(&bench, prompt, &played);
    try shelve(&bench, parameters, &cold);
    try equip(&bench, scene, roomy);

    const expect = struct {
        /// The tree began at 22:13 UTC, two hours ahead of which its local
        /// time was. A tail is of its own moment, and a text stands as deep
        /// as the host lets it.
        fn expect(head: []const protocol.definition.Rendered, tail: []const protocol.definition.Placed, start: []const u8) !void {
            try testing.expectEqualDeep(&[_]protocol.definition.Rendered{
                .{ .role = .system, .text = "At 00:13 Ann, Cy hear Bobby." },
                .{ .role = .system, .text = "Bobby is calm." },
                .{ .role = .system, .text = "Ann is early." },
            }, head);

            try testing.expectEqual(2, tail.len);
            try testing.expectEqualDeep(protocol.definition.Placed{ .depth = 32, .role = .system, .text = "Deep." }, tail[0]);
            try testing.expectEqual(0, tail[1].depth);
            try testing.expectEqual(.user, tail[1].role);
            try testing.expectStringStartsWith(tail[1].text, start);
        }
    }.expect;

    _ = try say(&bench, scene, operator, scene.bo, &.{"Good morning."});

    const said = try scene.annSays(&bench, "Hello.");
    const seen = (try bench.reply(operator, scene.preview(scene.bo))).@"generation.preview";

    try expect(seen.head, seen.tail, "It is 00:13, and ");

    bench.now += 60 * std.time.ms_per_min;
    bench.offset = 180;

    const sent = (try bench.send(operator, scene.start(said, scene.bo))).effects[0].generate;

    try expect(sent.head, sent.tail, "It is 02:13, and ");

    try testing.expectEqualStrings("Again, Bobby.", sent.phrases.next.?);
    try testing.expectEqual(200, sent.parameters.temperature);
    try testing.expectEqualDeep(&[_][]const u8{"\nAnn:"}, sent.parameters.stop);

    // Among three each other is named, and the speaker is not.
    try testing.expectEqualStrings("", sent.transcript[0].label);
    try testing.expectEqualStrings("Ann: ", sent.transcript[1].label);

    // It is nobody's to see but an operator's.
    try testing.expectEqualDeep(Failure{ .code = .forbidden }, try bench.refusal(ann_side, scene.preview(scene.bo)));
}

test "a head stays the same on every path of its tree, while the tail is written anew" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);

    const chance: protocol.definition.Body = .{ .prompt = .{ .parts = &.{
        .{ .what = .{ .text = .{ .text = "{{date}} {{time}} {{random:a,b,c,d,e,f,g,h}}{{roll:1000000}}" } } },
        .{ .what = .{ .slot = .history } },
        .{ .what = .{ .text = .{ .text = "{{date}} {{time}} {{random:a,b,c,d,e,f,g,h}}{{roll:1000000}}" } } },
    } } };

    try shelve(&bench, card, &calm);
    try shelve(&bench, persona, &early);
    try shelve(&bench, prompt, &chance);
    try shelve(&bench, parameters, &cold);
    try equip(&bench, scene, roomy);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var heads: std.ArrayList([]const u8) = .empty;
    var tails: std.ArrayList([]const u8) = .empty;

    const first = try scene.annSays(&bench, "Hello.");

    for (0..4) |round| {
        // The third goes back to where the first began.
        if (round == 2) _ = try bench.reply(operator, .{ .@"chat.move" = .{ .chat = scene.chat, .expect = try bench.head(scene), .to = first } });

        bench.now += 26 * std.time.ms_per_hour;
        bench.offset -= 60;

        const started = try bench.send(operator, scene.start(try bench.head(scene), scene.bo));
        const generate = started.effects[0].generate;

        try heads.append(arena.allocator(), try arena.allocator().dupe(u8, generate.head[0].text));
        try tails.append(arena.allocator(), try arena.allocator().dupe(u8, generate.tail[0].text));

        const generation = generate.generation;

        _ = try bench.report(generation, scenes.delta(0, .open, "Hm."));
        _ = try bench.report(generation, .finished);
    }

    for (heads.items) |head| try testing.expectEqualStrings(heads.items[0], head);

    for (tails.items, 0..) |tail, index| {
        for (tails.items[index + 1 ..]) |other| try testing.expect(!std.mem.eql(u8, tail, other));
    }
}

test "a generation asks for all that it reads at once, and takes the word of the storage for what is lost" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);

    for ([_]struct { Kind, model.Reference }{ .{ .card, card }, .{ .persona, persona }, .{ .prompt, prompt }, .{ .parameters, parameters }, .{ .lorebook, book } }) |one| {
        try know(&bench, one[0], one[1]);
    }

    try equip(&bench, scene, roomy);

    // Nothing is taken from a lorebook, and what Cy is bound to is nothing
    // to Bo.
    _ = try bench.reply(operator, scene.bind(scene.ann, (try scene.bound(&bench, scene.ann)).seq, .{ .human = .{ .persona = persona, .lorebooks = &.{book} } }));

    const start = scene.start(scene.root, scene.bo);
    const before = bench.kernel.fingerprint();
    const asked = try bench.feed(.{ .command = .{ .connection = operator, .command = start } });

    try testing.expectEqualDeep(&[_]model.Reference{ card, prompt, parameters, persona }, asked.answer.?.unread);
    try testing.expectEqual(before, bench.kernel.fingerprint());

    const body: protocol.definition.Body = .{ .card = .{} };

    const cases = [_]struct { kernel_zig.Input.Read.Found, Failure }{
        .{ .{ .lost = .damaged }, .{ .code = .damaged, .needs = persona } },
        .{ .{ .lost = .newer }, .{ .code = .newer, .needs = persona } },
        .{ .{ .lost = .full }, .{ .code = .full, .needs = persona } },
        .{ .{ .lost = .not_found }, .{ .code = .unbound, .needs = persona } },
        // The storage holds something else under the id by now.
        .{ .{ .body = &body }, .{ .code = .unbound, .needs = persona } },
    };

    for (cases) |case| {
        const found, const expected = case;

        const read = [_]kernel_zig.Input.Read{
            // A version of another definition that has the same id is another.
            .{ .reference = .{ .definition = card.definition, .version = persona.version }, .found = .{ .body = bench.bodies.get(persona.version).? } },
            .{ .reference = persona, .found = found },
            .{ .reference = card, .found = .{ .body = bench.bodies.get(card.version).? } },
            .{ .reference = prompt, .found = .{ .body = bench.bodies.get(prompt.version).? } },
            .{ .reference = parameters, .found = .{ .body = bench.bodies.get(parameters.version).? } },
        };

        const output = try bench.feed(.{ .command = .{ .connection = operator, .command = start, .read = &read } });

        try testing.expectEqualDeep(expected, output.answer.?.refused);
        try testing.expectEqual(before, bench.kernel.fingerprint());
    }

    // A command that is wrong in itself is told so before anything is read.
    const late = try bench.feed(.{ .command = .{ .connection = operator, .command = scene.start(.{ .bytes = @splat(0xee) }, scene.bo) } });

    try testing.expectEqual(.conflict, late.answer.?.refused.code);
}

/// Ninety tokens for a request while a count in it is an estimate, of
/// which a cut keeps half of what the head and the tail leave of a hundred.
const tight: model.Budget = .{ .window = 110, .reserve = 10 };

const wordy: protocol.definition.Body = .{ .card = .{
    .description = "0123456789",
    .examples = &.{ .{ .text = "abcdefghij" }, .{ .text = "klmnopqrst" } },
} };

const wordier: protocol.definition.Body = .{ .card = .{
    .description = "0123456789012345",
    .examples = &.{.{ .text = "abcd" }},
} };

test "the head is counted with the history, and beside a reported input by what it grew" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const later: model.Reference = .{ .definition = card.definition, .version = .{ .bytes = @splat(0xaa) } };

    try shelve(&bench, card, &wordy);
    try bench.shelve(later.version, &wordier);

    _ = try bench.reply(operator, scene.bind(scene.bo, (try scene.bound(&bench, scene.bo)).seq, .{ .character = .{ .card = card, .budget = tight } }));

    _ = try scene.annSays(&bench, "0123456789");

    const one = try scene.speak(&bench, scene.bo, "0123456789", &.{33});

    try testing.expectEqualDeep(model.Provenance.Input{ .estimate = 40, .reported = 33, .head = 30 }, one.input.?);

    // Thirty-three for all that the first held, and ten that were said.
    const two = try scene.speak(&bench, scene.bo, "0123456789", &.{45});

    try testing.expectEqualDeep(model.Provenance.Input{ .estimate = 43, .reported = 45, .head = 30 }, two.input.?);

    // The next card says ten bytes less, and nothing is taken off for it.
    _ = try bench.reply(operator, scene.bind(scene.bo, (try scene.bound(&bench, scene.bo)).seq, .{ .character = .{ .card = later, .budget = tight } }));

    const three = try scene.speak(&bench, scene.bo, "0123456789", &.{40});

    try testing.expectEqualDeep(model.Provenance.Input{ .estimate = 55, .reported = 40, .head = 20 }, three.input.?);

    // And the first card has ten more than the second.
    _ = try bench.reply(operator, scene.bind(scene.bo, (try scene.bound(&bench, scene.bo)).seq, .{ .character = .{ .card = card, .budget = tight } }));

    const four = try scene.speak(&bench, scene.bo, "0123456789", &.{});

    try testing.expectEqualDeep(model.Provenance.Input{ .estimate = 60, .reported = null, .head = 30 }, four.input.?);
}

test "the examples of a card leave at the first cut and stay out of what follows, and are in on a path without one" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);

    try shelve(&bench, card, &wordy);

    _ = try bench.reply(operator, scene.bind(scene.bo, (try scene.bound(&bench, scene.bo)).seq, .{ .character = .{ .card = card, .budget = tight } }));

    const first = try scene.annSays(&bench, "0123456789");
    const one = try scene.speak(&bench, scene.bo, "0123456789", &.{});

    try testing.expect(!one.input.?.lean);

    _ = try scene.annSays(&bench, "01234567890123456789");

    const two = try scene.speak(&bench, scene.bo, "0123456789", &.{});

    try testing.expectEqualDeep(model.Provenance.Input{ .estimate = 70, .reported = null, .head = 30 }, two.input.?);

    _ = try scene.annSays(&bench, "0123456789012345");

    // Ninety-six are too many. Without the examples the head leaves ninety,
    // and the history gets forty-five of them.
    const three = try scene.speak(&bench, scene.bo, "0123456789", &.{30});

    try testing.expectEqualDeep(model.Provenance.Input{ .estimate = 36, .reported = 30, .head = 10, .lean = true }, three.input.?);

    // There is room for them again, and they stay out.
    const four = try scene.speak(&bench, scene.bo, "0123456789", &.{});

    try testing.expectEqualDeep(model.Provenance.Input{ .estimate = 40, .reported = null, .head = 10, .lean = true }, four.input.?);

    _ = try bench.reply(operator, .{ .@"chat.move" = .{ .chat = scene.chat, .expect = try bench.head(scene), .to = first } });

    const again = (try bench.reply(operator, scene.preview(scene.bo))).@"generation.preview";

    try testing.expectEqual(3, again.head.len);
    try testing.expectEqual(40, again.total);
}

test "examples that leave no room for the only message are left out, and stay so" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);

    try shelve(&bench, card, &wordy);

    _ = try bench.reply(operator, scene.bind(scene.bo, (try scene.bound(&bench, scene.bo)).seq, .{ .character = .{ .card = card, .budget = .{ .window = 50, .reserve = 10 } } }));

    const said = try scene.annSays(&bench, "012345678901");
    const one = try scene.speak(&bench, scene.bo, "01", &.{});

    try testing.expectEqual(said, one.first.?);
    try testing.expectEqualDeep(model.Provenance.Input{ .estimate = 22, .reported = null, .head = 10, .lean = true }, one.input.?);

    const two = try scene.speak(&bench, scene.bo, "01", &.{});

    try testing.expectEqual(said, two.first.?);
    try testing.expectEqualDeep(model.Provenance.Input{ .estimate = 24, .reported = null, .head = 10, .lean = true }, two.input.?);
}

test "texts that come to more than a request may hold end a generation before any call" {
    var bench: Bench = .initWith(.{ .prompt_len = 40 });
    defer bench.deinit();

    const scene = try Scene.set(&bench);

    try shelve(&bench, card, &wordy);

    _ = try bench.reply(operator, scene.bind(scene.bo, (try scene.bound(&bench, scene.bo)).seq, .{ .character = .{ .card = card, .budget = roomy } }));

    const fits = (try bench.reply(operator, scene.preview(scene.bo))).@"generation.preview";

    try testing.expectEqual(30, fits.total);

    bench.kernel.limits.prompt_len = 29;

    const over = (try bench.reply(operator, scene.preview(scene.bo))).@"generation.preview";

    try testing.expect(over.overflows);
    try testing.expectEqual(0, over.head.len);

    const output = try bench.send(operator, scene.start(scene.root, scene.bo));

    try testing.expectEqual(0, output.effects.len);
    try testing.expectEqual(.context_overflow, (try scenes.first(output, operator, .@"generation.failed")).category);

    // Nothing that a request before it says of itself makes room for them.
    bench.kernel.limits.prompt_len = 40;

    _ = try scene.speak(&bench, scene.bo, "0123456789", &.{33});

    const nodes = bench.kernel.trees.values()[0].nodes.values();

    nodes[nodes.len - 1].provenance.?.input.?.head = std.math.maxInt(u64);
    bench.kernel.limits.prompt_len = 29;

    try testing.expect((try bench.reply(operator, scene.preview(scene.bo))).@"generation.preview".overflows);
}

test "a report of another assembler is of another text, and is not counted from" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);

    _ = try scene.annSays(&bench, "0123456789");
    _ = try scene.speak(&bench, scene.bo, "0123456789", &.{33});

    try testing.expectEqual(43, (try bench.reply(operator, scene.preview(scene.bo))).@"generation.preview".total);

    const nodes = bench.kernel.trees.values()[0].nodes.values();

    nodes[nodes.len - 1].provenance.?.assembler -= 1;

    try testing.expectEqual(20, (try bench.reply(operator, scene.preview(scene.bo))).@"generation.preview".total);
}

/// Says `parts` at the head as `author`, and returns the texts as they are
/// kept.
fn say(bench: *Bench, scene: Scene, connection: ConnectionId, author: protocol.id.ParticipantId, parts: []const []const u8) ![]const model.Part {
    const said = try bench.shelf.allocator().alloc(model.Part, parts.len);

    for (parts, said) |text, *part| part.* = .{ .visibility = .all, .content = .{ .text = text } };

    const node = (try bench.reply(connection, .{ .@"node.append" = .{
        .chat = scene.chat,
        .expect = try bench.head(scene),
        .author = author,
        .parts = said,
    } })).@"node.append".node;

    return bench.kernel.trees.values()[0].node(node).parts;
}

test "a message is kept with its macros replaced, by who writes it" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);

    try shelve(&bench, card, &calm);

    _ = try bench.reply(operator, scene.bind(scene.bo, (try scene.bound(&bench, scene.bo)).seq, playing(card)));

    const text = "{{user}} to {{char}} at {{isotime}}. {{description}}";

    // Bo greets, by the name on its card and in the local time.
    const greeted = try say(&bench, scene, operator, scene.bo, &.{text});

    try testing.expectEqualStrings("Ann to Bobby at 00:13. {{description}}", greeted[0].content.text);

    // An operator writes for Ann as well, who speaks to everyone.
    const written = try say(&bench, scene, operator, scene.ann, &.{text});

    try testing.expectEqualStrings("Ann to Bobby, Cy at 00:13. {{description}}", written[0].content.text);

    // Every macro that names it does so alike, whatever stands beside it.
    const alike = try say(&bench, scene, operator, scene.ann, &.{"{{group}}; {{notChar}}"});

    try testing.expectEqualStrings("Bobby, Cy; Bobby, Cy", alike[0].content.text);

    // What Ann writes tells it neither the name on a card nor where the
    // host is, and asks for no card.
    bench.bodies.clearRetainingCapacity();

    const said = try say(&bench, scene, ann_side, scene.ann, &.{text});

    try testing.expectEqualStrings("Ann to Bo, Cy at 22:13. {{description}}", said[0].content.text);

    // A card that is lost costs a message only the name on it, and so does
    // one whose name is blank or too long, and what is no card by now.
    const long: [(kernel_zig.Limits{}).name_len + 1]u8 = @splat('B');
    const unnamed = [_]?protocol.definition.Body{ null, .{ .card = .{ .nickname = " " } }, .{ .card = .{ .nickname = &long } }, early };

    for (&unnamed) |*held| {
        if (held.*) |*body| try bench.shelve(card.version, body);

        const plain = try say(&bench, scene, operator, scene.bo, &.{text});

        try testing.expectEqualStrings("Ann to Bo at 00:13. {{description}}", plain[0].content.text);
    }

    // What was drawn is so for good, and differs from part to part.
    const drawn = try say(&bench, scene, ann_side, scene.ann, &.{ "{{roll:1000000}}", "{{roll:1000000}}" });

    _ = try std.fmt.parseInt(u32, drawn[0].content.text, 10);

    try testing.expect(!std.mem.eql(u8, drawn[0].content.text, drawn[1].content.text));
}

test "a version that several are bound to is asked for once" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);

    try shelve(&bench, card, &calm);

    for ([_]protocol.id.ParticipantId{ scene.bo, scene.cy }) |character| {
        _ = try bench.reply(operator, scene.bind(character, (try scene.bound(&bench, character)).seq, playing(card)));
    }

    const asked = try bench.feed(.{ .command = .{ .connection = operator, .command = .{ .@"node.append" = .{
        .chat = scene.chat,
        .expect = scene.root,
        .author = scene.ann,
        .parts = &.{.{ .visibility = .all, .content = .{ .text = "{{group}}" } }},
    } } } });

    try testing.expectEqualDeep(&[_]model.Reference{card}, asked.answer.?.unread);

    const said = try say(&bench, scene, operator, scene.ann, &.{"{{group}}"});

    try testing.expectEqualStrings("Bobby, Bobby", said[0].content.text);
}

test "a message is bounded by what it says once its macros are replaced, and says something" {
    var bench: Bench = .initWith(.{ .text_len = 40 });
    defer bench.deinit();

    const scene = try Scene.set(&bench);

    const append = struct {
        fn append(scene_: Scene, comptime text: []const u8) Command {
            return .{ .@"node.append" = .{
                .chat = scene_.chat,
                .expect = scene_.root,
                .author = scene_.ann,
                .parts = &.{.{ .visibility = .all, .content = .{ .text = text } }},
            } };
        }
    }.append;

    const before = bench.kernel.fingerprint();

    const cases = [_]struct { Command, protocol.failure.Code }{
        .{ append(scene, "{{// nobody reads this}}"), .invalid_params },
        .{ append(scene, "{{trim}}\n{{noop}}"), .invalid_params },
        // Forty-one bytes of forty.
        .{ append(scene, "{{group}}{{group}}{{group}}{{group}} 1234"), .invalid_params },
        .{ append(scene, "{{roll:41d1}}"), .invalid_params },
    };

    for (cases, 0..) |case, number| {
        errdefer std.debug.print("case {d}\n", .{number});

        const command, const expected = case;

        try testing.expectEqual(expected, (try bench.refusal(ann_side, command)).code);
        try testing.expectEqual(before, bench.kernel.fingerprint());
    }

    // A tree is full by what is said as well.
    bench.kernel.limits.tree_len = 5;

    try testing.expectEqual(.full, (try bench.refusal(ann_side, append(scene, "{{group}}"))).code);

    bench.kernel.limits.tree_len = 6;

    _ = try bench.reply(ann_side, append(scene, "{{group}}{{// a word more}}"));

    try testing.expectEqual(6, bench.kernel.trees.values()[0].size);
}
