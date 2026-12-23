// SPDX-License-Identifier: MPL-2.0

//! What a request holds: the history from where its window begins, what the
//! definitions put before it and after it, and what all of that counts for.

const std = @import("std");
const effects = @import("effects");
const protocol = @import("protocol");

const ids = @import("../../ids.zig");
const scenes = @import("../scenes.zig");
const window = @import("../../context/window.zig");

const Answered = scenes.Answered;
const Bench = scenes.Bench;
const Body = protocol.definition.Body;
const Command = protocol.command.Command;
const Failure = protocol.failure.Failure;
const NodeId = protocol.id.NodeId;
const Placed = protocol.definition.Placed;
const Rendered = protocol.definition.Rendered;
const Scene = scenes.Scene;
const ann_side = scenes.ann_side;
const card = scenes.card;
const carrier = scenes.carrier;
const cy_side = scenes.cy_side;
const delta = scenes.delta;
const model = protocol.model;
const operator = scenes.operator;
const parameters = scenes.parameters;
const persona = scenes.persona;
const prompt = scenes.prompt;
const roomy = scenes.roomy;
const testing = std.testing;

/// A rest of a hundred tokens. Ninety are the limit while a count is an
/// estimate, and a cut keeps half of what the head and the tail leave of the
/// hundred.
const tight: model.Budget = .{ .window = 110, .reserve = 10 };

/// An answer of ten tokens, a byte to each.
const ten: []const u8 = "0123456789";

fn addsFive(phrases: effects.Phrases) effects.format.Cost {
    _ = phrases;

    return .{ .tokens = 5, .exact = false };
}

/// A text of `len` bytes, each of them `byte`, in static memory.
fn filled(comptime byte: u8, comptime len: usize) *const [len]u8 {
    const text: [len]u8 = @splat(byte);

    return &text;
}

/// Ann says twenty tokens and Bo answers ten, four times over under the
/// tight budget. The fourth request would hold a hundred and ten and is cut
/// down to Ann's third line. Returns what Ann said and what Bo answered.
fn talk(scene: Scene, bench: *Bench) !struct { [4]NodeId, [4]Answered } {
    var said: [4]NodeId = undefined;
    var answered: [4]Answered = undefined;

    inline for ("abcd", &said, &answered) |tag, *line, *reply| {
        line.* = try scene.annSays(bench, filled(tag, 20));
        reply.* = try scene.answer(bench, scene.bo, tight, ten);
    }

    return .{ said, answered };
}

test "the request for a generation carries the path as the speaker sees it" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);

    _ = try scene.annSays(&bench, "Hello.");
    _ = try scene.boGreets(&bench);

    const started = try bench.send(operator, scene.start(try bench.head(scene), scene.cy));
    const request = started.effects[0].generate;

    try testing.expectEqual(scene.cy, request.speaker);
    try testing.expectEqual(2, request.transcript.len);
    try testing.expectEqualStrings("Ann", request.transcript[0].name);
    try testing.expectEqualStrings("Bo", request.transcript[1].name);
    try testing.expectEqual(1, request.transcript[1].parts.len);
    try testing.expectEqualStrings("Good morning.", request.transcript[1].parts[0].content.text);
}

test "the requests of a session grow until a cut and grow again from it" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const said, const answered = try talk(scene, &bench);

    // Each request continues the one before it, node for node.
    for (answered[0..3], [_]usize{ 1, 3, 5 }, [_]u64{ 20, 50, 80 }) |reply, turns, estimate| {
        try testing.expectEqual(turns, reply.turns);
        try testing.expectEqual('a', reply.opens[0]);
        try testing.expectEqual(said[0], reply.provenance.first.?);
        try testing.expectEqual(estimate, reply.provenance.input.?.estimate);
        try testing.expectEqual(null, reply.provenance.input.?.reported);
    }

    // The cut leaves the kept share, and it lands on a node.
    try testing.expectEqual(3, answered[3].turns);
    try testing.expectEqual('c', answered[3].opens[0]);
    try testing.expectEqual(said[2], answered[3].provenance.first.?);
    try testing.expectEqual(50, answered[3].provenance.input.?.estimate);

    // The next request begins where the cut left the window.
    _ = try scene.annSays(&bench, filled('e', 20));

    const next = try scene.answer(&bench, scene.bo, tight, ten);

    try testing.expectEqual(5, next.turns);
    try testing.expectEqual('c', next.opens[0]);
    try testing.expectEqual(said[2], next.provenance.first.?);
    try testing.expectEqual(80, next.provenance.input.?.estimate);
}

test "a chat moved back takes the window that its own path records" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const said, const answered = try talk(scene, &bench);

    _ = try scene.annSays(&bench, filled('e', 20));

    const fifth = try scene.answer(&bench, scene.bo, tight, ten);

    // A branch at Bo's fourth answer begins where that answer's window
    // did. From the root it would hold a hundred and thirty and be cut.
    _ = try bench.reply(operator, .{ .@"chat.move" = .{
        .chat = scene.chat,
        .expect = fifth.node,
        .to = answered[3].node,
    } });

    _ = try scene.annSays(&bench, filled('y', 20));

    const forked = try scene.answer(&bench, scene.bo, tight, ten);

    try testing.expectEqual(5, forked.turns);
    try testing.expectEqual('c', forked.opens[0]);
    try testing.expectEqual(said[2], forked.provenance.first.?);

    // At Bo's second answer nothing was cut yet, and the path from there
    // knows nothing of the cut that came later on the other branch.
    _ = try bench.reply(operator, .{ .@"chat.move" = .{
        .chat = scene.chat,
        .expect = forked.node,
        .to = answered[1].node,
    } });

    _ = try scene.annSays(&bench, filled('x', 20));

    const branched = try scene.answer(&bench, scene.bo, tight, ten);

    try testing.expectEqual(5, branched.turns);
    try testing.expectEqual('a', branched.opens[0]);
    try testing.expectEqual(said[0], branched.provenance.first.?);
    try testing.expectEqual(80, branched.provenance.input.?.estimate);
}

test "a copy of a generated node is passed over for its window" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const said, const answered = try talk(scene, &bench);
    const again = try scene.annSays(&bench, filled('e', 20));

    // No command makes a copy yet, so the test puts one into the tree. It
    // names a window that begins later than the one of its path.
    const tree = bench.kernel.trees.get(scene.tree).?;

    const copy: model.Node = .{
        .id = .{ .bytes = @splat(0xc0) },
        .parent = again,
        .author = scene.bo,
        .parts = &.{.{ .visibility = .all, .content = .{ .text = "Copied." } }},
        .created = bench.now,
        .origin = .{ .copy_of = answered[3].node },
        .incomplete = false,
        .provenance = .{ .assembler = 1, .first = again, .input = null },
    };

    try tree.nodes.put(tree.gpa, copy.id, copy);

    tree.chats.getPtr(scene.chat).?.head = copy.id;

    // The search goes on past the copy to Bo's fourth answer, whose window
    // began at Ann's third line. A window read off the copy would hold two
    // turns, and one from the root would be cut.
    const next = try scene.answer(&bench, scene.bo, tight, "Hm.");

    try testing.expectEqual(6, next.turns);
    try testing.expectEqual('c', next.opens[0]);
    try testing.expectEqual(said[2], next.provenance.first.?);
    try testing.expectEqual(87, next.provenance.input.?.estimate);
}

test "a window begins where the last request of its own speaker did" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const said, _ = try talk(scene, &bench);

    // Cy has made no request on this path, so hers holds all of it.
    const for_cy = try scene.answer(&bench, scene.cy, roomy, ten);

    try testing.expectEqual(8, for_cy.turns);
    try testing.expectEqual(said[0], for_cy.provenance.first.?);

    // Cy's answer is the nearest generated node, and Bo's window still
    // begins where his own last request did.
    const for_bo = try scene.answer(&bench, scene.bo, tight, ten);

    try testing.expectEqual(5, for_bo.turns);
    try testing.expectEqual('c', for_bo.opens[0]);
    try testing.expectEqual(said[2], for_bo.provenance.first.?);
    try testing.expectEqual(70, for_bo.provenance.input.?.estimate);
}

test "the input a provider reported stands for the estimates in the next total" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);

    _ = try scene.annSays(&bench, filled('a', 20));

    // The provider took thirty where the estimate was twenty. What it
    // says a second time is dropped.
    const one = try scene.answerReporting(&bench, scene.bo, tight, ten, &.{ 30, 99 });

    try testing.expectEqualDeep(model.Provenance.Input{ .estimate = 20, .reported = 30 }, one.provenance.input.?);

    const second = try scene.annSays(&bench, filled('b', 20));

    // Thirty for what the first request held, and thirty estimated since.
    const two = try scene.answerReporting(&bench, scene.bo, tight, ten, &.{75});

    try testing.expectEqual(3, two.turns);
    try testing.expectEqualDeep(model.Provenance.Input{ .estimate = 60, .reported = 75 }, two.provenance.input.?);

    _ = try scene.annSays(&bench, filled('c', 20));

    // The estimates alone give eighty, which is within the limit. The
    // seventy-five reported make it a hundred and five, so the request is
    // cut, and what is left is counted in estimates again.
    const three = try scene.answer(&bench, scene.bo, tight, ten);

    try testing.expectEqual(3, three.turns);
    try testing.expectEqual('b', three.opens[0]);
    try testing.expectEqual(second, three.provenance.first.?);
    try testing.expectEqualDeep(model.Provenance.Input{ .estimate = 50, .reported = null, .lean = true }, three.provenance.input.?);
}

test "a reported input counts for the next request while the same format and model carry it" {
    // What the node says of the request before, and what carries the next.
    const cases = [_]struct { ?model.Carrier, model.Carrier, u64 }{
        // What the provider took, the answer, and what Ann said since.
        .{ carrier.named, carrier.named, 30 + 10 + 20 },
        .{ carrier.named, .{ .format = "words", .model = "a-model" }, 20 + 10 + 20 },
        .{ carrier.named, .{ .format = "bytes", .model = "another" }, 20 + 10 + 20 },
        // A node of an older core says nothing.
        .{ null, carrier.named, 20 + 10 + 20 },
    };

    for (cases) |case| {
        const remembered, const named, const expected = case;

        var bench: Bench = .init();
        defer bench.deinit();

        const scene = try Scene.set(&bench);

        _ = try scene.annSays(&bench, filled('a', 20));

        const answered = try scene.answerReporting(&bench, scene.bo, roomy, ten, &.{30});

        _ = try scene.annSays(&bench, filled('b', 20));

        bench.kernel.trees.get(scene.tree).?.nodes.getPtr(answered.node).?.provenance.?.carrier = remembered;
        bench.carrier.named = named;

        const next = try scene.answer(&bench, scene.bo, roomy, ten);

        try testing.expectEqual(expected, next.provenance.input.?.estimate);
        try testing.expectEqualDeep(named, next.provenance.carrier.?);
    }
}

test "a reported input is counted from its node past what the speaker does not see" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);

    // A note that Ann alone sees lies before Bo's answer and after it, so
    // the place of the answer on the path is not its place in what Bo sees.
    const aside: []const model.Part = &.{.{ .visibility = .{ .only = &.{scene.ann} }, .content = .{ .text = "An aside." } }};

    const hello = try scene.annSays(&bench, filled('a', 20));

    _ = try bench.reply(operator, .{ .@"node.append" = .{ .chat = scene.chat, .expect = hello, .author = scene.ann, .parts = aside } });

    const answered = try scene.answerReporting(&bench, scene.bo, tight, ten, &.{30});

    try testing.expectEqual(1, answered.turns);

    _ = try bench.reply(operator, .{ .@"node.append" = .{ .chat = scene.chat, .expect = answered.node, .author = scene.ann, .parts = aside } });
    _ = try scene.annSays(&bench, filled('b', 20));

    // Thirty reported for Ann's first line, ten for the answer, and twenty
    // for her second line.
    const next = try scene.answer(&bench, scene.bo, tight, ten);

    try testing.expectEqual(3, next.turns);
    try testing.expectEqual(60, next.provenance.input.?.estimate);
    try testing.expectEqual(hello, next.provenance.first.?);
}

test "a preview names what a generation then sends and changes nothing" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const said, const answered = try talk(scene, &bench);

    _ = try scene.annSays(&bench, filled('e', 20));
    _ = try scene.annSays(&bench, filled('f', 20));

    // Bo's last window began at Ann's third line and holds a hundred by
    // now, so it is cut down to his last answer and what Ann said since.
    const before = bench.kernel.fingerprint();
    const output = try bench.send(operator, scene.preview(scene.bo));
    const previewed = output.answer.?.reply.@"generation.preview";

    try testing.expectEqual(0, output.deliveries.len);
    try testing.expectEqual(0, output.records.len);
    try testing.expectEqual(0, output.effects.len);
    try testing.expectEqual(before, bench.kernel.fingerprint());

    try testing.expectEqual(said[2], answered[3].provenance.first.?);
    try testing.expectEqual(3, previewed.entered);
    try testing.expectEqual(3, previewed.cut);
    try testing.expectEqual(50, previewed.total);
    try testing.expectEqual(90, previewed.limit);
    try testing.expect(previewed.estimated);
    try testing.expect(!previewed.overflows);
    try testing.expectEqual(answered[3].node, previewed.first.?);

    // The reply lies in the arena that the next step takes back.
    const entered = previewed.entered;
    const total = previewed.total;
    const sent = try scene.answer(&bench, scene.bo, tight, ten);

    try testing.expectEqual(entered, sent.turns);
    try testing.expectEqual(total, sent.provenance.input.?.estimate);
    try testing.expectEqual(answered[3].node, sent.provenance.first.?);
}

test "a preview answers for a busy chat and tells of an overflow" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const said = try scene.annSays(&bench, filled('a', 20));

    // A rest of ten tokens, of which one is held back.
    try scene.allow(&bench, scene.cy, .{ .window = 20, .reserve = 10 });

    _ = try scene.generate(&bench, scene.bo);

    const whole = (try bench.reply(operator, scene.preview(scene.bo))).@"generation.preview";

    try testing.expectEqual(1, whole.entered);
    try testing.expectEqual(0, whole.cut);
    try testing.expectEqual(20, whole.total);
    try testing.expectEqual(said, whole.first.?);

    const small = (try bench.reply(operator, scene.preview(scene.cy))).@"generation.preview";

    try testing.expect(small.overflows);
    try testing.expectEqual(9, small.limit);
    try testing.expectEqual(20, small.total);
    try testing.expectEqual(said, small.first.?);
}

test "a last node larger than the limit ends the generation before any call" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const said = try scene.annSays(&bench, filled('a', 20));

    // A rest of ten tokens, of which one is held back.
    try scene.allow(&bench, scene.bo, .{ .window = 20, .reserve = 10 });

    const before = bench.kernel.fingerprint();
    const output = try bench.send(operator, scene.start(said, scene.bo));
    const started = try scenes.first(output, operator, .@"generation.started");
    const failed = try scenes.first(output, ann_side, .@"generation.failed");

    try testing.expectEqual(started.generation, output.answer.?.reply.@"generation.start".generation);
    try testing.expectEqual(started.generation, failed.generation);
    try testing.expectEqual(.context_overflow, failed.category);
    try testing.expectEqual(null, failed.node);
    try testing.expectEqual(0, output.effects.len);
    try testing.expectEqual(0, output.records.len);
    try testing.expectEqual(before, bench.kernel.fingerprint());

    // The chat is free, and a budget that holds the node is taken.
    try scene.allow(&bench, scene.bo, .{ .window = 33, .reserve = 10 });

    const fits = try bench.send(operator, scene.start(said, scene.bo));

    try testing.expectEqual(1, fits.effects[0].generate.transcript.len);
}

test "what a format adds to a request is counted, and alone can be more than the limit" {
    var bench: Bench = .init();
    defer bench.deinit();

    bench.carrier.measure.added = addsFive;

    const scene = try Scene.set(&bench);

    // A rest of four tokens does not hold the five that the format adds,
    // though no node enters.
    try scene.allow(&bench, scene.bo, .{ .window = 14, .reserve = 10 });

    const empty = (try bench.reply(operator, scene.preview(scene.bo))).@"generation.preview";

    try testing.expect(empty.overflows);
    try testing.expectEqual(null, empty.first);
    try testing.expectEqual(0, empty.entered);
    try testing.expectEqual(5, empty.total);

    const output = try bench.send(operator, scene.start(scene.root, scene.bo));
    const failed = try scenes.first(output, operator, .@"generation.failed");

    try testing.expectEqual(.context_overflow, failed.category);
    try testing.expectEqual(0, output.effects.len);

    // A request that fits records its count with what the format adds.
    _ = try scene.annSays(&bench, filled('a', 20));
    try scene.allow(&bench, scene.bo, roomy);

    const whole = (try bench.reply(operator, scene.preview(scene.bo))).@"generation.preview";

    try testing.expectEqual(25, whole.total);
    try testing.expect(whole.estimated);

    const sent = try scene.answer(&bench, scene.bo, roomy, ten);

    try testing.expectEqual(25, sent.provenance.input.?.estimate);
}

test "a speaker that sees no node of the path is called with an empty history" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);

    _ = try bench.reply(operator, .{ .@"node.append" = .{
        .chat = scene.chat,
        .expect = scene.root,
        .author = scene.bo,
        .parts = &.{.{ .visibility = .{ .only = &.{scene.bo} }, .content = .{ .text = "She is late." } }},
    } });

    // A reserve one below the window leaves a rest, and nothing fills it.
    const alone = try scene.answer(&bench, scene.cy, .{ .window = 8, .reserve = 7 }, "Anyone?");

    try testing.expectEqual(0, alone.turns);
    try testing.expectEqual(null, alone.provenance.first);
    try testing.expectEqual(0, alone.provenance.input.?.estimate);

    // A request that held no node recorded none, and the next one begins
    // at the first node its speaker sees.
    const next = try scene.answer(&bench, scene.cy, roomy, "Hello?");

    try testing.expectEqual(1, next.turns);
    try testing.expectEqualStrings("Anyone?", next.opens);
    try testing.expectEqual(alone.node, next.provenance.first.?);
}

test "a node costs each speaker what that speaker sees of it" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const spoken = try scene.boGreets(&bench);
    const for_cy = try scene.answer(&bench, scene.cy, roomy, "Morning.");

    try testing.expectEqual(13, for_cy.provenance.input.?.estimate);

    _ = try bench.reply(operator, .{ .@"chat.move" = .{ .chat = scene.chat, .expect = for_cy.node, .to = spoken } });

    const for_bo = try scene.answer(&bench, scene.bo, roomy, "Well.");

    try testing.expectEqual(26, for_bo.provenance.input.?.estimate);
}

test "what a provenance tells of its request reaches an operator and not another participant" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);

    _ = try bench.reply(operator, scene.bind(scene.ann, null, .{ .human = .{} }));

    const said = try scene.annSays(&bench, "Hello.");
    const generation = try scene.generate(&bench, scene.bo);
    const moment: model.Moment = .{ .time = bench.now, .offset = bench.offset, .seed = ids.seedOf(@splat(bench.tick)) };

    _ = try bench.report(generation, delta(0, .open, "Hi."));

    const done = try bench.report(generation, .finished);

    const whole: model.Provenance = .{
        .assembler = window.version,
        .first = said,
        .input = .{ .estimate = 6, .reported = null },
        .carrier = carrier.named,
        // What Cy is bound to made nothing of it.
        .bindings = &.{
            .{ .participant = scene.bo, .seq = 3, .binding = .{ .character = .{ .budget = roomy } } },
            .{ .participant = scene.ann, .seq = 5, .binding = .{ .human = .{} } },
        },
        .moment = moment,
    };

    const without: model.Provenance = .{ .assembler = window.version, .first = null, .input = null };

    try testing.expectEqualDeep(whole, (try scenes.first(done, operator, .@"node.added")).node.provenance.?);
    try testing.expectEqualDeep(whole, done.records[0].body.@"node.added".node.provenance.?);
    try testing.expectEqualDeep(without, (try scenes.first(done, ann_side, .@"node.added")).node.provenance.?);
    try testing.expectEqualDeep(without, (try scenes.first(done, cy_side, .@"node.added")).node.provenance.?);

    // A read projects it as an event does.
    const read: Command = .{ .@"chat.read" = .{ .chat = scene.chat, .limit = 1 } };

    try testing.expectEqualDeep(whole, (try bench.reply(operator, read)).@"chat.read".nodes[0].provenance.?);
    try testing.expectEqualDeep(without, (try bench.reply(cy_side, read)).@"chat.read".nodes[0].provenance.?);
}

const calm: Body = .{ .card = .{ .nickname = "Bobby", .description = "{{char}} is calm." } };
const early: Body = .{ .persona = .{ .description = "{{user}} is early." } };
const cold: Body = .{ .parameters = .{ .temperature = 200, .stop = &.{"\n{{user}}:"} } };

const played: Body = .{ .prompt = .{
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

    try bench.define(card, &calm);
    try bench.define(persona, &early);
    try bench.define(prompt, &played);
    try bench.define(parameters, &cold);
    try scene.equip(&bench, roomy);

    const expect = struct {
        /// The tree began at 22:13 UTC, two hours ahead of which its local
        /// time was. A tail is of its own moment, and a text stands as deep
        /// as the host lets it.
        fn expect(head: []const Rendered, tail: []const Placed, start: []const u8) !void {
            try testing.expectEqualDeep(&[_]Rendered{
                .{ .role = .system, .text = "At 00:13 Ann, Cy hear Bobby." },
                .{ .role = .system, .text = "Bobby is calm." },
                .{ .role = .system, .text = "Ann is early." },
            }, head);

            try testing.expectEqual(2, tail.len);
            try testing.expectEqualDeep(Placed{ .depth = 32, .role = .system, .text = "Deep." }, tail[0]);
            try testing.expectEqual(0, tail[1].depth);
            try testing.expectEqual(.user, tail[1].role);
            try testing.expectStringStartsWith(tail[1].text, start);
        }
    }.expect;

    _ = try bench.reply(operator, scene.say(scene.root, scene.bo, "Good morning."));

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

    const chance: Body = .{ .prompt = .{ .parts = &.{
        .{ .what = .{ .text = .{ .text = "{{date}} {{time}} {{random:a,b,c,d,e,f,g,h}}{{roll:1000000}}" } } },
        .{ .what = .{ .slot = .history } },
        .{ .what = .{ .text = .{ .text = "{{date}} {{time}} {{random:a,b,c,d,e,f,g,h}}{{roll:1000000}}" } } },
    } } };

    try bench.define(card, &calm);
    try bench.define(persona, &early);
    try bench.define(prompt, &chance);
    try bench.define(parameters, &cold);
    try scene.equip(&bench, roomy);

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

        _ = try bench.report(generation, delta(0, .open, "Hm."));
        _ = try bench.report(generation, .finished);
    }

    for (heads.items) |head| try testing.expectEqualStrings(heads.items[0], head);

    for (tails.items, 0..) |tail, index| {
        for (tails.items[index + 1 ..]) |other| try testing.expect(!std.mem.eql(u8, tail, other));
    }
}

const wordy: Body = .{ .card = .{
    .description = "0123456789",
    .examples = &.{ .{ .text = "abcdefghij" }, .{ .text = "klmnopqrst" } },
} };

const wordier: Body = .{ .card = .{
    .description = "0123456789012345",
    .examples = &.{.{ .text = "abcd" }},
} };

test "the head is counted with the history, and beside a reported input by what it grew" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const later: model.Reference = .{ .definition = card.definition, .version = .{ .bytes = @splat(0xaa) } };

    try bench.define(card, &wordy);
    try bench.shelve(later.version, &wordier);
    try scene.rebind(&bench, scene.bo, .{ .character = .{ .card = card, .budget = tight } });

    _ = try scene.annSays(&bench, "0123456789");

    const one = try scene.speak(&bench, scene.bo, "0123456789", &.{33});

    try testing.expectEqualDeep(model.Provenance.Input{ .estimate = 40, .reported = 33, .head = 30 }, one.provenance.input.?);

    // Thirty-three for all that the first held, and ten that were said.
    const two = try scene.speak(&bench, scene.bo, "0123456789", &.{45});

    try testing.expectEqualDeep(model.Provenance.Input{ .estimate = 43, .reported = 45, .head = 30 }, two.provenance.input.?);

    // The next card says ten bytes less, and nothing is taken off for it.
    try scene.rebind(&bench, scene.bo, .{ .character = .{ .card = later, .budget = tight } });

    const three = try scene.speak(&bench, scene.bo, "0123456789", &.{40});

    try testing.expectEqualDeep(model.Provenance.Input{ .estimate = 55, .reported = 40, .head = 20 }, three.provenance.input.?);

    // And the first card has ten more than the second.
    try scene.rebind(&bench, scene.bo, .{ .character = .{ .card = card, .budget = tight } });

    const four = try scene.speak(&bench, scene.bo, "0123456789", &.{});

    try testing.expectEqualDeep(model.Provenance.Input{ .estimate = 60, .reported = null, .head = 30 }, four.provenance.input.?);
}

test "the examples of a card leave at the first cut and stay out of what follows, and are in on a path without one" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);

    try bench.define(card, &wordy);
    try scene.rebind(&bench, scene.bo, .{ .character = .{ .card = card, .budget = tight } });

    const first = try scene.annSays(&bench, "0123456789");
    const one = try scene.speak(&bench, scene.bo, "0123456789", &.{});

    try testing.expect(!one.provenance.input.?.lean);

    _ = try scene.annSays(&bench, "01234567890123456789");

    const two = try scene.speak(&bench, scene.bo, "0123456789", &.{});

    try testing.expectEqualDeep(model.Provenance.Input{ .estimate = 70, .reported = null, .head = 30 }, two.provenance.input.?);

    _ = try scene.annSays(&bench, "0123456789012345");

    // Ninety-six are too many. Without the examples the head leaves ninety,
    // and the history gets forty-five of them.
    const three = try scene.speak(&bench, scene.bo, "0123456789", &.{30});

    try testing.expectEqualDeep(model.Provenance.Input{ .estimate = 36, .reported = 30, .head = 10, .lean = true }, three.provenance.input.?);

    // There is room for them again, and they stay out.
    const four = try scene.speak(&bench, scene.bo, "0123456789", &.{});

    try testing.expectEqualDeep(model.Provenance.Input{ .estimate = 40, .reported = null, .head = 10, .lean = true }, four.provenance.input.?);

    _ = try bench.reply(operator, .{ .@"chat.move" = .{ .chat = scene.chat, .expect = try bench.head(scene), .to = first } });

    const again = (try bench.reply(operator, scene.preview(scene.bo))).@"generation.preview";

    try testing.expectEqual(3, again.head.len);
    try testing.expectEqual(40, again.total);
}

test "examples that leave no room for the only message are left out, and stay so" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);

    try bench.define(card, &wordy);
    try scene.rebind(&bench, scene.bo, .{ .character = .{ .card = card, .budget = .{ .window = 50, .reserve = 10 } } });

    const said = try scene.annSays(&bench, "012345678901");
    const one = try scene.speak(&bench, scene.bo, "01", &.{});

    try testing.expectEqual(said, one.provenance.first.?);
    try testing.expectEqualDeep(model.Provenance.Input{ .estimate = 22, .reported = null, .head = 10, .lean = true }, one.provenance.input.?);

    const two = try scene.speak(&bench, scene.bo, "01", &.{});

    try testing.expectEqual(said, two.provenance.first.?);
    try testing.expectEqualDeep(model.Provenance.Input{ .estimate = 24, .reported = null, .head = 10, .lean = true }, two.provenance.input.?);
}

test "texts that come to more than a request may hold end a generation before any call" {
    var bench: Bench = .initWith(.{ .prompt_len = 40 });
    defer bench.deinit();

    const scene = try Scene.set(&bench);

    try bench.define(card, &wordy);
    try scene.rebind(&bench, scene.bo, .{ .character = .{ .card = card, .budget = roomy } });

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
