// SPDX-License-Identifier: MPL-2.0

//! The kernel driven as the runtime layer drives it, with a clock and an
//! entropy that the test fixes.

const std = @import("std");
const protocol = @import("protocol");
const effects = @import("effects");

const kernel_zig = @import("../kernel.zig");
const step_zig = @import("../step.zig");

const testing = std.testing;
const Body = protocol.event.Body;
const Command = protocol.command.Command;
const ConnectionId = kernel_zig.ConnectionId;
const Failure = protocol.failure.Failure;
const GenerationId = protocol.id.GenerationId;
const Input = kernel_zig.Input;
const NodeId = protocol.id.NodeId;
const Output = kernel_zig.Output;
const ParticipantId = protocol.id.ParticipantId;
const Reply = protocol.command.Reply;
const model = protocol.model;

const operator: ConnectionId = @fromBackingInt(1);
const ann_side: ConnectionId = @fromBackingInt(2);
const cy_side: ConnectionId = @fromBackingInt(3);

const Bench = struct {
    kernel: kernel_zig.Kernel,
    arena: std.heap.ArenaAllocator,
    now: i64 = 1_700_000_000_000,
    tick: u8 = 0,
    /// While set, the time and the entropy stand still, as they would if
    /// the runtime layer repeated them.
    frozen: bool = false,

    fn init() Bench {
        return .initWith(.{});
    }

    fn initWith(limits: kernel_zig.Limits) Bench {
        return .{ .kernel = .init(testing.allocator, limits), .arena = .init(testing.allocator) };
    }

    fn deinit(bench: *Bench) void {
        bench.kernel.deinit();
        bench.arena.deinit();
    }

    /// The output holds until the next call, which reuses the arena.
    fn feed(bench: *Bench, what: Input.What) !Output {
        _ = bench.arena.reset(.retain_capacity);

        if (!bench.frozen) {
            bench.now += 1;
            bench.tick +%= 1;
        }

        return bench.kernel.step(bench.arena.allocator(), .{
            .now = bench.now,
            .entropy = @splat(bench.tick),
            .what = what,
        });
    }

    fn send(bench: *Bench, connection: ConnectionId, command: Command) !Output {
        return bench.feed(.{ .command = .{ .connection = connection, .command = command } });
    }

    fn reply(bench: *Bench, connection: ConnectionId, command: Command) !Reply {
        const output = try bench.send(connection, command);

        return switch (output.answer.?) {
            .reply => |accepted| accepted,
            .refused => error.TestUnexpectedResult,
        };
    }

    fn refusal(bench: *Bench, connection: ConnectionId, command: Command) !Failure {
        const output = try bench.send(connection, command);

        return switch (output.answer.?) {
            .reply => error.TestUnexpectedResult,
            .refused => |refused| refused,
        };
    }

    fn connect(bench: *Bench, connection: ConnectionId, role: model.Role) !void {
        _ = try bench.feed(.{ .opened = .{ .connection = connection, .role = role } });
        _ = try bench.reply(connection, .{ .hello = .{ .versions = &.{protocol.version} } });
    }

    fn report(bench: *Bench, generation: GenerationId, item: effects.Item) !Output {
        return bench.feed(.{ .effect = .{ .generation = generation, .item = item } });
    }

    fn head(bench: *Bench, scene: Scene) !NodeId {
        const read = try bench.reply(operator, .{ .@"tree.read" = .{ .tree = scene.tree } });

        return read.@"tree.read".chats[0].head;
    }
};

/// A tree with a human, Ann, and two characters, Bo and Cy; an operator;
/// and a connection for Ann and for Cy.
const Scene = struct {
    tree: protocol.id.TreeId,
    root: NodeId,
    chat: protocol.id.ChatId,
    ann: ParticipantId,
    bo: ParticipantId,
    cy: ParticipantId,

    fn set(bench: *Bench) !Scene {
        try bench.connect(operator, .operator);

        const created = (try bench.reply(operator, .{ .@"tree.create" = .{
            .participants = &.{
                .{ .kind = .human, .name = "Ann" },
                .{ .kind = .character, .name = "Bo" },
                .{ .kind = .character, .name = "Cy" },
            },
            .chat = "main",
        } })).@"tree.create";

        const scene: Scene = .{
            .tree = created.tree,
            .root = created.root,
            .chat = created.chat,
            .ann = created.participants[0],
            .bo = created.participants[1],
            .cy = created.participants[2],
        };

        try bench.connect(ann_side, .{ .participant = scene.ann });
        try bench.connect(cy_side, .{ .participant = scene.cy });

        return scene;
    }

    /// The text is known at compile time, so that the part it makes lives
    /// in static memory and outlasts the call.
    fn say(scene: Scene, expect: NodeId, author: ParticipantId, comptime text: []const u8) Command {
        return .{ .@"node.append" = .{
            .chat = scene.chat,
            .expect = expect,
            .author = author,
            .parts = &.{.{ .visibility = .all, .content = .{ .text = text } }},
        } };
    }

    fn generate(scene: Scene, bench: *Bench, as: ParticipantId) !GenerationId {
        const expect = try bench.head(scene);

        const started = try bench.reply(operator, .{ .@"generation.start" = .{
            .chat = scene.chat,
            .expect = expect,
            .as = as,
        } });

        return started.@"generation.start".generation;
    }
};

fn delta(part: u32, hidden: bool, text: []const u8) effects.Item {
    return .{ .delta = .{ .part = part, .hidden = hidden, .text = text } };
}

/// The events of one kind that `output` addresses to `connection`.
fn received(output: Output, connection: ConnectionId, name: protocol.event.Name) usize {
    var count: usize = 0;

    for (output.deliveries) |delivery| {
        if (delivery.connection == connection and delivery.event.body == name) count += 1;
    }

    return count;
}

fn first(output: Output, connection: ConnectionId, name: protocol.event.Name) !Body {
    for (output.deliveries) |delivery| {
        if (delivery.connection == connection and delivery.event.body == name) return delivery.event.body;
    }

    return error.TestExpectedEqual;
}

test "the same inputs give the same state and the same ids" {
    var one: Bench = .init();
    defer one.deinit();

    var two: Bench = .init();
    defer two.deinit();

    const scene_one = try Scene.set(&one);
    const scene_two = try Scene.set(&two);

    for ([_]*Bench{ &one, &two }, [_]Scene{ scene_one, scene_two }) |bench, scene| {
        _ = try bench.reply(ann_side, scene.say(scene.root, scene.ann, "Hello."));

        const generation = try scene.generate(bench, scene.bo);

        _ = try bench.report(generation, delta(0, false, "Hi."));
        _ = try bench.report(generation, .finished);
    }

    try testing.expect(scene_one.tree.eql(scene_two.tree));
    try testing.expect((try one.head(scene_one)).eql(try two.head(scene_two)));
    try testing.expectEqual(one.kernel.fingerprint(), two.kernel.fingerprint());
}

test "a participant writes as itself and reads its projection" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);

    const said = (try bench.reply(ann_side, scene.say(scene.root, scene.ann, "Hello."))).@"node.append".node;
    const forged = try bench.refusal(ann_side, scene.say(said, scene.bo, "I am Bo."));

    try testing.expectEqual(.forbidden, forged.code);

    _ = try bench.reply(operator, .{ .@"node.append" = .{
        .chat = scene.chat,
        .expect = said,
        .author = scene.bo,
        .parts = &.{
            .{ .visibility = .{ .only = &.{scene.bo} }, .content = .{ .text = "She is early." } },
            .{ .visibility = .all, .content = .{ .text = "Good morning." } },
        },
    } });

    const read: Command = .{ .@"chat.read" = .{ .chat = scene.chat, .limit = 10 } };
    const for_operator = (try bench.reply(operator, read)).@"chat.read".nodes;

    try testing.expectEqual(@as(usize, 3), for_operator.len);
    try testing.expectEqual(@as(usize, 2), for_operator[0].parts.len);
    try testing.expect(for_operator[2].id.eql(scene.root));

    const for_ann = (try bench.reply(ann_side, read)).@"chat.read".nodes;

    try testing.expectEqual(@as(usize, 1), for_ann[0].parts.len);
    try testing.expectEqualStrings("Good morning.", for_ann[0].parts[0].content.text);
}

test "a streamed generation reaches each receiver as it may see it" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const generation = try scene.generate(&bench, scene.bo);

    const thought = try bench.report(generation, delta(0, true, "She is early."));

    try testing.expectEqual(@as(usize, 1), received(thought, operator, .@"generation.delta"));
    try testing.expectEqual(@as(usize, 0), received(thought, ann_side, .@"generation.delta"));
    try testing.expectEqual(@as(usize, 0), received(thought, cy_side, .@"generation.delta"));
    try testing.expectEqual(@as(usize, 0), thought.records.len);

    const speech = try bench.report(generation, delta(1, false, "Good "));

    try testing.expectEqual(@as(usize, 1), received(speech, operator, .@"generation.delta"));
    try testing.expectEqual(@as(usize, 1), received(speech, ann_side, .@"generation.delta"));

    // Ann does not see the thought, so the speech is her first part, and
    // no number is missing where the thought went by.
    const for_ann_delta = (try first(speech, ann_side, .@"generation.delta")).@"generation.delta";
    const for_operator_delta = (try first(speech, operator, .@"generation.delta")).@"generation.delta";
    const before = speech.deliveries[0].event.seq;

    try testing.expectEqual(@as(u32, 0), for_ann_delta.part);
    try testing.expectEqual(@as(u32, 1), for_operator_delta.part);

    _ = try bench.report(generation, delta(1, false, "morning."));

    const done = try bench.report(generation, .finished);

    for (done.deliveries) |delivery| {
        if (delivery.connection != ann_side) continue;

        const expected: u64 = switch (delivery.event.body) {
            .@"node.added" => before + 1,
            else => before + 2,
        };

        try testing.expectEqual(expected, delivery.event.seq);
    }

    try testing.expectEqual(before + 1, done.records[0].seq);
    try testing.expectEqual(before + 2, done.records[1].seq);
    const for_operator = (try first(done, operator, .@"node.added")).@"node.added".node;
    const for_ann = (try first(done, ann_side, .@"node.added")).@"node.added".node;
    const finished = (try first(done, operator, .@"generation.finished")).@"generation.finished";

    try testing.expectEqual(@as(usize, 2), for_operator.parts.len);
    try testing.expectEqualStrings("She is early.", for_operator.parts[0].content.text);
    try testing.expectEqualStrings("Good morning.", for_operator.parts[1].content.text);
    try testing.expect(!for_operator.incomplete);
    try testing.expectEqual(@as(usize, 1), for_ann.parts.len);
    try testing.expectEqualStrings("Good morning.", for_ann.parts[0].content.text);
    try testing.expect(finished.node.?.eql(for_operator.id));

    // The storage takes the node whole and none of the deltas.
    try testing.expectEqual(@as(usize, 2), done.records.len);
    try testing.expectEqual(@as(usize, 2), done.records[0].body.@"node.added".node.parts.len);
    try testing.expect((try bench.head(scene)).eql(for_operator.id));
}

test "the request for a generation carries the path as the speaker sees it" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const said = (try bench.reply(ann_side, scene.say(scene.root, scene.ann, "Hello."))).@"node.append".node;

    _ = try bench.reply(operator, .{ .@"node.append" = .{
        .chat = scene.chat,
        .expect = said,
        .author = scene.bo,
        .parts = &.{
            .{ .visibility = .{ .only = &.{scene.bo} }, .content = .{ .text = "She is early." } },
            .{ .visibility = .all, .content = .{ .text = "Good morning." } },
        },
    } });

    const expect = try bench.head(scene);

    const started = try bench.send(operator, .{ .@"generation.start" = .{
        .chat = scene.chat,
        .expect = expect,
        .as = scene.cy,
    } });

    const request = started.effects[0].generate;

    try testing.expect(request.speaker.eql(scene.cy));
    try testing.expectEqual(@as(usize, 2), request.transcript.len);
    try testing.expectEqualStrings("Ann", request.transcript[0].name);
    try testing.expectEqualStrings("Bo", request.transcript[1].name);
    try testing.expectEqual(@as(usize, 1), request.transcript[1].parts.len);
    try testing.expectEqualStrings("Good morning.", request.transcript[1].parts[0].content.text);
}

test "a canceled generation keeps the text it received and none when none arrived" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const generation = try scene.generate(&bench, scene.bo);

    _ = try bench.report(generation, delta(0, false, "Good mor"));

    const canceled = try bench.send(operator, .{ .@"generation.cancel" = .{ .generation = generation } });
    const kept = (try first(canceled, operator, .@"node.added")).@"node.added".node;
    const stopped = (try first(canceled, operator, .@"generation.canceled")).@"generation.canceled";

    try testing.expect(canceled.answer.? == .reply);
    try testing.expect(canceled.effects[0].cancel.generation.eql(generation));
    try testing.expect(kept.incomplete);
    try testing.expectEqualStrings("Good mor", kept.parts[0].content.text);
    try testing.expect(stopped.node.?.eql(kept.id));

    const empty = try scene.generate(&bench, scene.bo);
    const again = try bench.send(operator, .{ .@"generation.cancel" = .{ .generation = empty } });
    const nothing = (try first(again, operator, .@"generation.canceled")).@"generation.canceled";

    try testing.expectEqual(null, nothing.node);
    try testing.expectEqual(@as(usize, 0), received(again, operator, .@"node.added"));
    try testing.expect((try bench.head(scene)).eql(kept.id));
}

test "a failed generation keeps its text and names why it failed" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const generation = try scene.generate(&bench, scene.bo);

    _ = try bench.report(generation, delta(0, false, "Good"));

    const failed = try bench.report(generation, .{ .failed = .rate_limited });
    const told = (try first(failed, operator, .@"generation.failed")).@"generation.failed";
    const kept = (try first(failed, operator, .@"node.added")).@"node.added".node;

    try testing.expectEqual(.rate_limited, told.category);
    try testing.expect(told.node.?.eql(kept.id));
    try testing.expect(kept.incomplete);

    const late = try bench.report(generation, delta(0, false, " morning."));

    try testing.expectEqual(@as(usize, 0), late.deliveries.len);
    try testing.expectEqual(@as(usize, 0), late.records.len);
}

test "a format that breaks the order of the parts ends the generation" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const generation = try scene.generate(&bench, scene.bo);
    const broken = try bench.report(generation, delta(3, false, "out of order"));
    const told = (try first(broken, operator, .@"generation.failed")).@"generation.failed";

    try testing.expectEqual(.invalid_response, told.category);
    try testing.expectEqual(null, told.node);
    try testing.expect(broken.effects[0].cancel.generation.eql(generation));
    try testing.expect((try bench.head(scene)).eql(scene.root));
}

test "a stale head is a conflict and a generating chat is busy" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const said = (try bench.reply(ann_side, scene.say(scene.root, scene.ann, "Hello."))).@"node.append".node;
    const stale = try bench.refusal(ann_side, scene.say(scene.root, scene.ann, "Hello again."));

    try testing.expectEqual(.conflict, stale.code);
    try testing.expect(stale.head.?.eql(said));

    _ = try scene.generate(&bench, scene.bo);

    const busy = [_]Command{
        scene.say(said, scene.ann, "Wait."),
        .{ .@"chat.move" = .{ .chat = scene.chat, .expect = said, .to = scene.root } },
        .{ .@"generation.start" = .{ .chat = scene.chat, .expect = said, .as = scene.cy } },
    };

    for (busy) |command| {
        try testing.expectEqual(.busy, (try bench.refusal(operator, command)).code);
    }
}

test "a refused command leaves the state as it was" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const said = (try bench.reply(ann_side, scene.say(scene.root, scene.ann, "Hello."))).@"node.append".node;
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
        .{ ann_side, .{ .@"generation.start" = .{ .chat = scene.chat, .expect = said, .as = scene.bo } }, .forbidden },
        .{ operator, .{ .@"generation.start" = .{ .chat = scene.chat, .expect = said, .as = scene.ann } }, .invalid_params },
        .{ ann_side, .{ .@"generation.cancel" = .{ .generation = .{ .bytes = @splat(0xee) } } }, .forbidden },
        .{ operator, .{ .@"generation.cancel" = .{ .generation = .{ .bytes = @splat(0xee) } } }, .not_found },
    };

    for (cases) |case| {
        const connection, const command, const code = case;
        const before = bench.kernel.fingerprint();
        const output = try bench.send(connection, command);

        try testing.expectEqual(code, output.answer.?.refused.code);
        try testing.expectEqual(@as(usize, 0), output.deliveries.len);
        try testing.expectEqual(@as(usize, 0), output.records.len);
        try testing.expectEqual(@as(usize, 0), output.effects.len);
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

    try testing.expectEqual(@as(usize, 1), received(said, operator, .@"node.added"));
    try testing.expectEqual(@as(usize, 1), received(said, cy_side, .@"node.added"));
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

test "a composed node that is discarded leaves the arena of its tree where it was" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);

    var work: step_zig.Step = .init(&bench.kernel, bench.arena.allocator(), bench.now, @splat(0));

    const located = try work.locate(.operator, scene.chat);

    const draft: step_zig.Draft = .{
        .author = scene.ann,
        .parts = &.{.{ .visibility = .all, .content = .{ .text = "Hello." } }},
        .incomplete = false,
    };

    const discarded = try work.compose(located, draft);

    discarded.discard();

    const next = try work.compose(located, draft);
    defer next.discard();

    // The next copy lies where the discarded one lay, so nothing of it
    // stayed behind.
    try testing.expectEqual(discarded.block.ptr, next.block.ptr);
}

test "a generation that produced no text adds no node" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const generation = try scene.generate(&bench, scene.bo);
    const done = try bench.report(generation, .finished);
    const finished = (try first(done, operator, .@"generation.finished")).@"generation.finished";

    try testing.expectEqual(null, finished.node);
    try testing.expectEqual(@as(usize, 0), done.records.len);
    try testing.expect((try bench.head(scene)).eql(scene.root));

    // The chat is free again.
    _ = try bench.reply(ann_side, scene.say(scene.root, scene.ann, "Hello?"));
}

test "a delta without text is a fault of the format" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const generation = try scene.generate(&bench, scene.bo);
    const empty = try bench.report(generation, delta(0, false, ""));
    const told = (try first(empty, operator, .@"generation.failed")).@"generation.failed";

    try testing.expectEqual(.invalid_response, told.category);
    try testing.expectEqual(null, told.node);
}

test "a tree that holds as much as it may refuses more" {
    var bench: Bench = .initWith(.{ .nodes = 3, .tree_len = 16 });
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const first_said = (try bench.reply(ann_side, scene.say(scene.root, scene.ann, "Hello."))).@"node.append".node;
    const too_long = try bench.refusal(ann_side, scene.say(first_said, scene.ann, "Much too long."));

    try testing.expectEqual(.full, too_long.code);

    const second_said = (try bench.reply(ann_side, scene.say(first_said, scene.ann, "Hi."))).@"node.append".node;
    const too_many = try bench.refusal(ann_side, scene.say(second_said, scene.ann, "x"));

    try testing.expectEqual(.full, too_many.code);

    const no_room = try bench.refusal(operator, .{ .@"generation.start" = .{
        .chat = scene.chat,
        .expect = second_said,
        .as = scene.bo,
    } });

    try testing.expectEqual(.full, no_room.code);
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
