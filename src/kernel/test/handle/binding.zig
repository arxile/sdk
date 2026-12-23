// SPDX-License-Identifier: MPL-2.0

//! What the participants of a chat are bound to: who sets it, who learns of
//! it, and what a generation asks for on its account.

const std = @import("std");
const protocol = @import("protocol");

const kernel_zig = @import("../../kernel.zig");
const scenes = @import("../scenes.zig");

const Bench = scenes.Bench;
const Body = protocol.event.Body;
const Command = protocol.command.Command;
const ConnectionId = kernel_zig.ConnectionId;
const Failure = protocol.failure.Failure;
const Input = kernel_zig.Input;
const Kind = protocol.definition.Kind;
const Scene = scenes.Scene;
const Unknown = kernel_zig.Answer.Unknown;
const ann_side = scenes.ann_side;
const book = scenes.book;
const card = scenes.card;
const cy_side = scenes.cy_side;
const model = protocol.model;
const operator = scenes.operator;
const parameters = scenes.parameters;
const persona = scenes.persona;
const playing = scenes.playing;
const prompt = scenes.prompt;
const roomy = scenes.roomy;
const testing = std.testing;

test "a binding reaches an operator whole, and a participant as a change that names nothing" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const binding: model.Binding = .{ .human = .{ .persona = persona, .lorebooks = &.{book} } };

    try bench.know(.persona, persona);
    try bench.know(.lorebook, book);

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

    try bench.know(.card, card);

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

    try bench.know(.card, card);
    try bench.know(.lorebook, book);

    // Two of the three that the chat may name.
    try scene.rebind(&bench, scene.cy, .{ .character = .{ .card = card, .lorebooks = &.{book}, .budget = roomy } });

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
    try scene.rebind(&bench, scene.cy, playing(card));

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

        try bench.know(kind, reference);
    }

    _ = try bench.reply(operator, command);
}

test "a generation is refused while a version that it takes is gone, and asks for none that it does not" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);

    try bench.know(.card, card);
    try bench.know(.persona, persona);
    try bench.know(.lorebook, book);

    try scene.rebind(&bench, scene.bo, playing(card));
    try scene.rebind(&bench, scene.cy, .{ .character = .{ .lorebooks = &.{book}, .budget = roomy } });

    _ = try bench.reply(operator, scene.bind(scene.ann, null, .{ .human = .{ .persona = persona } }));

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

        try bench.know(kind, reference);
    }

    _ = try scene.generate(&bench, scene.bo);
}

test "a generation that finds a book in the place of its card lacks the card" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);

    try bench.know(.card, card);
    try scene.rebind(&bench, scene.bo, playing(card));

    // The storage may hold another definition under the id by now.
    bench.kernel.forget(card.definition);

    try bench.know(.lorebook, card);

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

test "a generation asks for all that it reads at once, and takes the word of the storage for what is lost" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);

    for ([_]struct { Kind, model.Reference }{ .{ .card, card }, .{ .persona, persona }, .{ .prompt, prompt }, .{ .parameters, parameters }, .{ .lorebook, book } }) |one| {
        const kind, const reference = one;

        try bench.know(kind, reference);
    }

    try scene.equip(&bench, roomy);

    // Nothing is taken from a lorebook, and what Cy is bound to is nothing
    // to Bo.
    try scene.rebind(&bench, scene.ann, .{ .human = .{ .persona = persona, .lorebooks = &.{book} } });

    const start = scene.start(scene.root, scene.bo);
    const before = bench.kernel.fingerprint();
    const asked = try bench.feed(.{ .command = .{ .connection = operator, .command = start } });

    try testing.expectEqualDeep(&[_]model.Reference{ card, prompt, parameters, persona }, asked.answer.?.unread);
    try testing.expectEqual(before, bench.kernel.fingerprint());

    const body: protocol.definition.Body = .{ .card = .{} };

    const cases = [_]struct { Input.Read.Found, Failure }{
        .{ .{ .lost = .damaged }, .{ .code = .damaged, .needs = persona } },
        .{ .{ .lost = .newer }, .{ .code = .newer, .needs = persona } },
        .{ .{ .lost = .full }, .{ .code = .full, .needs = persona } },
        .{ .{ .lost = .not_found }, .{ .code = .unbound, .needs = persona } },
        // The storage holds something else under the id by now.
        .{ .{ .body = &body }, .{ .code = .unbound, .needs = persona } },
    };

    for (cases) |case| {
        const found, const expected = case;

        const read = [_]Input.Read{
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
