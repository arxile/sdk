// SPDX-License-Identifier: MPL-2.0

//! Connections, trees, chats, and messages: who may do what, what of it a
//! participant sees, and how a message is kept.

const std = @import("std");
const protocol = @import("protocol");

const kernel_zig = @import("../../kernel.zig");
const scenes = @import("../scenes.zig");

const Bench = scenes.Bench;
const Body = protocol.definition.Body;
const Command = protocol.command.Command;
const ConnectionId = kernel_zig.ConnectionId;
const NodeId = protocol.id.NodeId;
const ParticipantId = protocol.id.ParticipantId;
const Scene = scenes.Scene;
const ann_side = scenes.ann_side;
const card = scenes.card;
const cy_side = scenes.cy_side;
const delta = scenes.delta;
const first = scenes.first;
const model = protocol.model;
const operator = scenes.operator;
const playing = scenes.playing;
const received = scenes.received;
const roomy = scenes.roomy;
const testing = std.testing;

test "the same inputs give the same state and the same ids" {
    var one: Bench = .init();
    defer one.deinit();

    var two: Bench = .init();
    defer two.deinit();

    const scene_one = try Scene.set(&one);
    const scene_two = try Scene.set(&two);

    for ([_]*Bench{ &one, &two }, [_]Scene{ scene_one, scene_two }) |bench, scene| {
        _ = try scene.annSays(bench, "Hello.");

        const generation = try scene.generate(bench, scene.bo);

        _ = try bench.report(generation, delta(0, .open, "Hi."));
        _ = try bench.report(generation, .finished);
    }

    try testing.expectEqual(scene_two.tree, scene_one.tree);
    try testing.expectEqual(try two.head(scene_two), try one.head(scene_one));
    try testing.expectEqual(one.kernel.fingerprint(), two.kernel.fingerprint());
}

test "a participant hears of its tree as it is made, and not where the host is" {
    const create: Command = .{ .@"tree.create" = .{ .participants = &.{.{ .kind = .human, .name = "Ann" }}, .chat = "main" } };

    var earlier: Bench = .init();
    defer earlier.deinit();

    earlier.frozen = true;

    try earlier.connect(operator, .operator);

    // The same time and entropy make the same ids, so Ann is known before
    // the second kernel has a tree for it.
    const ann = (try earlier.reply(operator, create)).@"tree.create".participants[0];

    var bench: Bench = .init();
    defer bench.deinit();

    bench.frozen = true;

    try bench.connect(operator, .operator);
    try bench.connect(ann_side, .{ .participant = ann });

    const created = try bench.send(operator, create);

    try testing.expectEqual(bench.offset, (try first(created, operator, .@"tree.created")).offset);
    try testing.expectEqual(null, (try first(created, ann_side, .@"tree.created")).offset);
}

test "a participant writes as itself and reads its projection" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);

    const said = try scene.annSays(&bench, "Hello.");
    const forged = try bench.refusal(ann_side, scene.say(said, scene.bo, "I am Bo."));

    try testing.expectEqual(.forbidden, forged.code);

    _ = try scene.boGreets(&bench);

    const read: Command = .{ .@"chat.read" = .{ .chat = scene.chat, .limit = 10 } };
    const for_operator = (try bench.reply(operator, read)).@"chat.read".nodes;

    try testing.expectEqual(3, for_operator.len);
    try testing.expectEqual(2, for_operator[0].parts.len);
    try testing.expectEqual(scene.root, for_operator[2].id);

    const for_ann = (try bench.reply(ann_side, read)).@"chat.read".nodes;

    try testing.expectEqual(1, for_ann[0].parts.len);
    try testing.expectEqualStrings("Good morning.", for_ann[0].parts[0].content.text);
}

test "a stale head is a conflict and a generating chat is busy" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const said = try scene.annSays(&bench, "Hello.");
    const stale = try bench.refusal(ann_side, scene.say(scene.root, scene.ann, "Hello again."));

    try testing.expectEqual(.conflict, stale.code);
    try testing.expectEqual(said, stale.head.?);

    _ = try scene.generate(&bench, scene.bo);

    const busy = [_]Command{
        scene.say(said, scene.ann, "Wait."),
        .{ .@"chat.move" = .{ .chat = scene.chat, .expect = said, .to = scene.root } },
        scene.start(said, scene.cy),
        // Bo has a binding, so this one conflicts as well.
        scene.bind(scene.bo, null, .{ .character = .{ .budget = roomy } }),
    };

    for (busy) |command| {
        try testing.expectEqual(.busy, (try bench.refusal(operator, command)).code);
    }
}

test "a refused command leaves the state as it was" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const said = try scene.annSays(&bench, "Hello.");
    const stranger: ConnectionId = @fromBackingInt(9);
    const unknown: NodeId = .{ .bytes = @splat(0xee) };

    _ = try bench.feed(.{ .opened = .{ .connection = stranger, .role = .operator } });

    const Case = struct { ConnectionId, Command, protocol.failure.Code };

    const cases = [_]Case{
        .{ stranger, scene.say(said, scene.ann, "No greeting yet."), .forbidden },
        .{ stranger, .{ .hello = .{ .versions = &.{protocol.version + 1} } }, .invalid_params },
        .{ operator, .{ .hello = .{ .versions = &.{protocol.version} } }, .forbidden },
        .{ operator, scene.say(said, scene.ann, ""), .invalid_params },
        .{ ann_side, .{ .@"tree.create" = .{ .participants = &.{.{ .kind = .human, .name = "Dee" }}, .chat = "x" } }, .forbidden },
        .{ operator, .{ .@"tree.create" = .{ .participants = &.{}, .chat = "x" } }, .invalid_params },
        .{ operator, .{ .@"tree.create" = .{ .participants = &.{.{ .kind = .human, .name = "" }}, .chat = "x" } }, .invalid_params },
        .{ operator, .{ .@"tree.read" = .{ .tree = .{ .bytes = @splat(0xee) } } }, .not_found },
        .{ operator, .{ .@"chat.read" = .{ .chat = .{ .bytes = @splat(0xee) }, .limit = 1 } }, .not_found },
        .{ ann_side, .{ .@"chat.move" = .{ .chat = scene.chat, .expect = said, .to = scene.root } }, .forbidden },
        .{ operator, .{ .@"chat.move" = .{ .chat = scene.chat, .expect = said, .to = unknown } }, .not_found },
        .{ operator, .{ .@"chat.move" = .{ .chat = scene.chat, .expect = scene.root, .to = scene.root } }, .conflict },
        .{ operator, scene.say(said, .{ .bytes = @splat(0xee) }, "Nobody."), .not_found },
        .{ operator, .{ .@"node.append" = .{ .chat = scene.chat, .expect = said, .author = scene.ann, .parts = &.{} } }, .invalid_params },
        .{ operator, scene.say(said, scene.ann, "\xff\xfe"), .invalid_params },
        .{ operator, .{ .@"node.append" = .{
            .chat = scene.chat,
            .expect = said,
            .author = scene.ann,
            .parts = &.{.{ .visibility = .{ .only = &.{} }, .content = .{ .text = "For nobody." } }},
        } }, .invalid_params },
        .{ ann_side, scene.start(said, scene.bo), .forbidden },
        .{ operator, scene.start(said, scene.ann), .invalid_params },
        .{ ann_side, scene.preview(scene.bo), .forbidden },
        .{ operator, scene.preview(scene.ann), .invalid_params },
        .{ operator, scene.preview(.{ .bytes = @splat(0xee) }), .not_found },
        .{ operator, .{ .@"generation.preview" = .{ .chat = .{ .bytes = @splat(0xee) }, .as = scene.bo } }, .not_found },
        .{ ann_side, .{ .@"generation.cancel" = .{ .generation = .{ .bytes = @splat(0xee) } } }, .forbidden },
        .{ operator, .{ .@"generation.cancel" = .{ .generation = .{ .bytes = @splat(0xee) } } }, .not_found },
    };

    for (cases) |case| {
        const connection, const command, const code = case;
        const before = bench.kernel.fingerprint();
        const output = try bench.send(connection, command);

        try testing.expectEqual(code, output.answer.?.refused.code);
        try testing.expectEqual(0, output.deliveries.len);
        try testing.expectEqual(0, output.records.len);
        try testing.expectEqual(0, output.effects.len);
        try testing.expectEqual(before, bench.kernel.fingerprint());
    }
}

test "a tree is hidden from a participant of another tree" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);

    const other = (try bench.reply(operator, .{ .@"tree.create" = .{
        .participants = &.{.{ .kind = .human, .name = "Dee" }},
        .chat = "elsewhere",
    } })).@"tree.create";

    const hidden = try bench.refusal(ann_side, .{ .@"chat.read" = .{ .chat = other.chat, .limit = 1 } });

    try testing.expectEqual(.not_found, hidden.code);

    const said = try bench.send(ann_side, scene.say(scene.root, scene.ann, "Hello."));

    try testing.expectEqual(1, received(said, operator, .@"node.added"));
    try testing.expectEqual(1, received(said, cy_side, .@"node.added"));
}

test "a connection opened twice keeps its role" {
    var bench: Bench = .init();
    defer bench.deinit();

    _ = try Scene.set(&bench);

    const before = bench.kernel.fingerprint();

    _ = try bench.feed(.{ .opened = .{ .connection = ann_side, .role = .operator } });

    try testing.expectEqual(before, bench.kernel.fingerprint());

    // A connection opened anew would be greeted here, as an operator.
    const greeted = try bench.refusal(ann_side, .{ .hello = .{ .versions = &.{protocol.version} } });

    try testing.expectEqual(.forbidden, greeted.code);
}

test "a tree that holds as much as it may refuses more" {
    var bench: Bench = .initWith(.{ .nodes = 3, .tree_len = 16 });
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const first_said = try scene.annSays(&bench, "Hello.");
    const too_long = try bench.refusal(ann_side, scene.say(first_said, scene.ann, "Much too long."));

    try testing.expectEqual(.full, too_long.code);

    const second_said = try scene.annSays(&bench, "Hi.");
    const too_many = try bench.refusal(ann_side, scene.say(second_said, scene.ann, "x"));

    try testing.expectEqual(.full, too_many.code);

    const no_room = try bench.refusal(operator, scene.start(second_said, scene.bo));

    try testing.expectEqual(.full, no_room.code);
}

test "a name, a text, and a read are each held to a limit of their own" {
    // The limits differ, so that one taken for another shows.
    var bench: Bench = .initWith(.{ .name_len = 4, .read = 2, .text_len = 8 });
    defer bench.deinit();

    const scene = try Scene.set(&bench);

    _ = try scene.annSays(&bench, "Hello.");

    const said = try scene.annSays(&bench, "Hi, Bo.!");
    const too_long = try bench.refusal(ann_side, scene.say(said, scene.ann, "Hi, Bo.!!"));

    try testing.expectEqual(.invalid_params, too_long.code);

    // The path holds three nodes, its root among them.
    const read = try bench.reply(operator, .{ .@"chat.read" = .{ .chat = scene.chat, .limit = 100 } });

    try testing.expectEqual(2, read.@"chat.read".nodes.len);

    const names = [_]struct { []const u8, []const u8, bool }{
        .{ "main", "Anna", true },
        .{ "mains", "Anna", false },
        .{ "main", "Annie", false },
    };

    for (names) |case| {
        const chat, const participant, const taken = case;

        const output = try bench.send(operator, .{ .@"tree.create" = .{
            .participants = &.{.{ .kind = .human, .name = participant }},
            .chat = chat,
        } });

        try testing.expectEqual(taken, output.answer.? == .reply);
    }
}

test "the participants of a tree and the parts of a node are each held to a limit of their own" {
    // As many as the scene has, and one less.
    var bench: Bench = .initWith(.{ .participants = 3, .parts = 2 });
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const crowd: [4]Command.TreeCreate.NewParticipant = @splat(.{ .kind = .human, .name = "Dee" });
    const crowded = try bench.refusal(operator, .{ .@"tree.create" = .{ .participants = &crowd, .chat = "main" } });

    try testing.expectEqual(.invalid_params, crowded.code);

    const everyone: model.Visibility = .{ .only = &.{ scene.ann, scene.bo, scene.cy } };
    const parts: [3]model.Part = @splat(.{ .visibility = everyone, .content = .{ .text = "Hello." } });

    var append: Command.NodeAppend = .{ .chat = scene.chat, .expect = scene.root, .author = scene.ann, .parts = &parts };

    try testing.expectEqual(.invalid_params, (try bench.refusal(operator, .{ .@"node.append" = append })).code);

    append.parts = parts[0..2];

    _ = try bench.reply(operator, .{ .@"node.append" = append });

    // A reply may have no more than a message.
    const generation = try scene.generate(&bench, scene.bo);

    _ = try bench.report(generation, delta(0, .hidden, "Well."));
    _ = try bench.report(generation, delta(1, .open, "So,"));

    const over = try bench.report(generation, delta(2, .hidden, "Hm."));

    try testing.expectEqual(.invalid_response, (try first(over, operator, .@"generation.failed")).category);
}

test "a repeated time and entropy do not replace what exists" {
    var bench: Bench = .init();
    defer bench.deinit();

    try bench.connect(operator, .operator);

    const create: Command = .{ .@"tree.create" = .{
        .participants = &.{.{ .kind = .human, .name = "Ann" }},
        .chat = "main",
    } };

    bench.frozen = true;

    const one = (try bench.reply(operator, create)).@"tree.create";
    const one_tree = one.tree;
    const one_chat = one.chat;
    const one_ann = one.participants[0];
    const two = (try bench.reply(operator, create)).@"tree.create";

    try testing.expect(!one_tree.eql(two.tree));
    try testing.expect(!one_chat.eql(two.chat));
    try testing.expect(!one_ann.eql(two.participants[0]));

    // Both trees are there, each with its own chat.
    _ = try bench.reply(operator, .{ .@"chat.read" = .{ .chat = one_chat, .limit = 1 } });
    _ = try bench.reply(operator, .{ .@"chat.read" = .{ .chat = two.chat, .limit = 1 } });
}

/// What the card of a character says in the tests of messages.
const calm: Body = .{ .card = .{ .nickname = "Bobby", .description = "{{char}} is calm." } };

/// Says `parts` at the head as `author`, and returns what is kept of them.
fn kept(bench: *Bench, scene: Scene, connection: ConnectionId, author: ParticipantId, parts: []const []const u8) ![]const model.Part {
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

    try bench.define(card, &calm);
    try scene.rebind(&bench, scene.bo, playing(card));

    const text = "{{user}} to {{char}} at {{isotime}}. {{description}}";

    // Bo greets, by the name on its card and in the local time.
    const greeted = try kept(&bench, scene, operator, scene.bo, &.{text});

    try testing.expectEqualStrings("Ann to Bobby at 00:13. {{description}}", greeted[0].content.text);

    // An operator writes for Ann as well, who speaks to everyone.
    const written = try kept(&bench, scene, operator, scene.ann, &.{text});

    try testing.expectEqualStrings("Ann to Bobby, Cy at 00:13. {{description}}", written[0].content.text);

    // Every macro that names it does so alike, whatever stands beside it.
    const alike = try kept(&bench, scene, operator, scene.ann, &.{"{{group}}; {{notChar}}"});

    try testing.expectEqualStrings("Bobby, Cy; Bobby, Cy", alike[0].content.text);

    // What Ann writes tells it neither the name on a card nor where the
    // host is, and asks for no card.
    bench.bodies.clearRetainingCapacity();

    const said = try kept(&bench, scene, ann_side, scene.ann, &.{text});

    try testing.expectEqualStrings("Ann to Bo, Cy at 22:13. {{description}}", said[0].content.text);

    // A card that is lost costs a message only the name on it, and so does
    // one whose name is blank or too long, and what is no card by now.
    const long: [(kernel_zig.Limits{}).name_len + 1]u8 = @splat('B');
    const unnamed = [_]?Body{ null, .{ .card = .{ .nickname = " " } }, .{ .card = .{ .nickname = &long } }, .{ .persona = .{} } };

    for (&unnamed) |*held| {
        if (held.*) |*body| try bench.shelve(card.version, body);

        const plain = try kept(&bench, scene, operator, scene.bo, &.{text});

        try testing.expectEqualStrings("Ann to Bo at 00:13. {{description}}", plain[0].content.text);
    }

    // What was drawn is so for good, and differs from part to part.
    const drawn = try kept(&bench, scene, ann_side, scene.ann, &.{ "{{roll:1000000}}", "{{roll:1000000}}" });

    _ = try std.fmt.parseInt(u32, drawn[0].content.text, 10);

    try testing.expect(!std.mem.eql(u8, drawn[0].content.text, drawn[1].content.text));
}

test "a version that several are bound to is asked for once" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);

    try bench.define(card, &calm);

    for ([_]ParticipantId{ scene.bo, scene.cy }) |character| try scene.rebind(&bench, character, playing(card));

    const asked = try bench.feed(.{ .command = .{ .connection = operator, .command = scene.say(scene.root, scene.ann, "{{group}}") } });

    try testing.expectEqualDeep(&[_]model.Reference{card}, asked.answer.?.unread);

    const said = try kept(&bench, scene, operator, scene.ann, &.{"{{group}}"});

    try testing.expectEqualStrings("Bobby, Bobby", said[0].content.text);
}

test "a message is bounded by what it says once its macros are replaced, and says something" {
    var bench: Bench = .initWith(.{ .text_len = 40 });
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const before = bench.kernel.fingerprint();

    const refused = [_]Command{
        scene.say(scene.root, scene.ann, "{{// nobody reads this}}"),
        scene.say(scene.root, scene.ann, "{{trim}}\n{{noop}}"),
        // Forty-one bytes of forty.
        scene.say(scene.root, scene.ann, "{{group}}{{group}}{{group}}{{group}} 1234"),
        scene.say(scene.root, scene.ann, "{{roll:41d1}}"),
    };

    for (refused, 0..) |command, number| {
        errdefer std.debug.print("case {d}\n", .{number});

        try testing.expectEqual(.invalid_params, (try bench.refusal(ann_side, command)).code);
        try testing.expectEqual(before, bench.kernel.fingerprint());
    }

    // A tree is full by what is said as well.
    bench.kernel.limits.tree_len = 5;

    try testing.expectEqual(.full, (try bench.refusal(ann_side, scene.say(scene.root, scene.ann, "{{group}}"))).code);

    bench.kernel.limits.tree_len = 6;

    _ = try scene.annSays(&bench, "{{group}}{{// a word more}}");

    try testing.expectEqual(6, bench.kernel.trees.values()[0].size);
}
