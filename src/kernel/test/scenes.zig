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

/// A token to a byte of text, so that a test reads a cost off the length of
/// what was said. The kernel may not import the extensions, so its tests
/// bring a measure of their own.
pub fn byByte(speaker: ParticipantId, turn: effects.Request.Turn) effects.format.Cost {
    _ = speaker;

    var tokens: u32 = 0;

    for (turn.parts) |part| tokens += @intCast(part.content.text.len);

    return .{ .tokens = tokens, .exact = false };
}

/// A budget that no test here fills.
const roomy: model.Budget = .{ .window = 1 << 20, .reserve = 1 << 10 };

/// A rest of a hundred tokens: fifty kept after a cut, and ninety the limit
/// while the costs are estimates.
const tight: model.Budget = .{ .window = 110, .reserve = 10 };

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
        return .{
            .kernel = .init(testing.allocator, limits, .{ .turn = byByte, .added = .nothing }),
            .arena = .init(testing.allocator),
        };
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

    fn start(scene: Scene, expect: NodeId, as: ParticipantId, budget: model.Budget) Command {
        return .{ .@"generation.start" = .{ .chat = scene.chat, .expect = expect, .as = as, .budget = budget } };
    }

    fn preview(scene: Scene, as: ParticipantId, budget: model.Budget) Command {
        return .{ .@"generation.preview" = .{ .chat = scene.chat, .as = as, .budget = budget } };
    }

    fn generate(scene: Scene, bench: *Bench, as: ParticipantId) !GenerationId {
        const started = try bench.reply(operator, scene.start(try bench.head(scene), as, roomy));

        return started.@"generation.start".generation;
    }

    /// Generates a reply at the head under `budget` and finishes it.
    fn answer(scene: Scene, bench: *Bench, as: ParticipantId, budget: model.Budget, comptime text: []const u8) !Answered {
        return scene.answerReporting(bench, as, budget, text, &.{});
    }

    /// As `answer`, with a provider that says what it took for the
    /// request, once for each of `reports`, before its text.
    fn answerReporting(
        scene: Scene,
        bench: *Bench,
        as: ParticipantId,
        budget: model.Budget,
        comptime text: []const u8,
        reports: []const u64,
    ) !Answered {
        const started = try bench.send(operator, scene.start(try bench.head(scene), as, budget));
        const generation = started.answer.?.reply.@"generation.start".generation;
        const transcript = started.effects[0].generate.transcript;

        // The transcript lies in the arena that the next step takes back;
        // the text of a part lies in the tree and stays.
        const turns = transcript.len;
        const opens = if (turns == 0) "" else transcript[0].parts[0].content.text;

        for (reports) |tokens| _ = try bench.report(generation, .{ .input = tokens });

        _ = try bench.report(generation, delta(0, false, text));

        const done = try bench.report(generation, .finished);
        const node = (try first(done, operator, .@"node.added")).@"node.added".node;

        return .{ .turns = turns, .opens = opens, .node = node.id, .provenance = node.provenance.? };
    }
};

/// A finished generation: what its request held and what it added.
const Answered = struct {
    turns: usize,
    /// The text that opens the first turn; empty without a turn.
    opens: []const u8,
    node: NodeId,
    provenance: model.Provenance,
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

    const started = try bench.send(operator, scene.start(try bench.head(scene), scene.cy, roomy));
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

test "what a provider says of a fault goes to an operator alone, cut where a character ends" {
    var bench: Bench = .init();
    defer bench.deinit();

    // The bound falls inside the second letter of the word.
    bench.kernel.limits.fault_len = 13;

    const scene = try Scene.set(&bench);
    const generation = try scene.generate(&bench, scene.bo);

    const failed = try bench.report(generation, .{ .failed = .{
        .category = .invalid_request,
        .message = "Too long: \u{442}\u{43e}\u{43a}\u{435}\u{43d}\u{44b}",
    } });

    const told = (try first(failed, operator, .@"generation.failed")).@"generation.failed";
    const withheld = (try first(failed, ann_side, .@"generation.failed")).@"generation.failed";

    try testing.expectEqualStrings("Too long: \u{442}", told.message.?);
    try testing.expectEqual(.invalid_request, withheld.category);
    try testing.expectEqual(null, withheld.message);

    // Bytes that are no text are not shown, and a fault that says nothing
    // carries nothing.
    for ([_][]const u8{ "Too \xff long", "" }) |message| {
        const next = try scene.generate(&bench, scene.bo);
        const silent = try bench.report(next, .{ .failed = .{ .category = .unavailable, .message = message } });

        try testing.expectEqual(null, (try first(silent, operator, .@"generation.failed")).@"generation.failed".message);
    }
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
        scene.start(said, scene.cy, roomy),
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
        .{ ann_side, scene.start(said, scene.bo, roomy), .forbidden },
        .{ operator, scene.start(said, scene.ann, roomy), .invalid_params },
        .{ operator, scene.start(said, scene.bo, .{ .window = 0, .reserve = 0 }), .invalid_params },
        .{ operator, scene.start(said, scene.bo, .{ .window = 8, .reserve = 8 }), .invalid_params },
        .{ operator, scene.start(said, scene.bo, .{ .window = 8, .reserve = 9 }), .invalid_params },
        .{ operator, scene.start(said, scene.bo, .{ .window = 8, .reserve = 0 }), .invalid_params },
        .{ operator, scene.start(said, scene.bo, .{ .window = 8, .reserve = 1, .keep = 0 }), .invalid_params },
        .{ operator, scene.start(said, scene.bo, .{ .window = 8, .reserve = 1, .keep = 1001 }), .invalid_params },
        .{ ann_side, scene.preview(scene.bo, roomy), .forbidden },
        .{ operator, scene.preview(scene.ann, roomy), .invalid_params },
        .{ operator, scene.preview(.{ .bytes = @splat(0xee) }, roomy), .not_found },
        .{ operator, scene.preview(scene.bo, .{ .window = 8, .reserve = 8 }), .invalid_params },
        .{ operator, .{ .@"generation.preview" = .{ .chat = .{ .bytes = @splat(0xee) }, .as = scene.bo, .budget = roomy } }, .not_found },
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
    try testing.expect(!finished.cut);
    try testing.expectEqual(@as(usize, 0), done.records.len);
    try testing.expect((try bench.head(scene)).eql(scene.root));

    // The chat is free again.
    _ = try bench.reply(ann_side, scene.say(scene.root, scene.ann, "Hello?"));
}

test "a reply that the provider cut before any text finishes with no node and says so" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const generation = try scene.generate(&bench, scene.bo);
    const done = try bench.report(generation, .truncated);
    const finished = (try first(done, operator, .@"generation.finished")).@"generation.finished";

    try testing.expectEqual(null, finished.node);
    try testing.expect(finished.cut);
    try testing.expectEqual(@as(usize, 0), received(done, operator, .@"generation.failed"));
    try testing.expect((try bench.head(scene)).eql(scene.root));
}

test "a reply that the provider cut finishes with its node marked incomplete" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const started = try bench.send(operator, scene.start(scene.root, scene.bo, roomy));
    const generation = started.answer.?.reply.@"generation.start".generation;

    // The reply may take what the budget reserves for it.
    try testing.expectEqual(roomy.reserve, started.effects[0].generate.reply);

    _ = try bench.report(generation, delta(0, false, "Good mor"));

    const done = try bench.report(generation, .truncated);
    const finished = (try first(done, operator, .@"generation.finished")).@"generation.finished";
    const node = (try first(done, operator, .@"node.added")).@"node.added".node;

    try testing.expect(finished.node.?.eql(node.id));
    try testing.expect(finished.cut);
    try testing.expect(node.incomplete);
    try testing.expectEqual(@as(usize, 0), received(done, operator, .@"generation.failed"));
    try testing.expect((try bench.head(scene)).eql(node.id));

    // The request that continues the reply says that it was cut.
    const next = try bench.send(operator, scene.start(node.id, scene.bo, roomy));
    const transcript = next.effects[0].generate.transcript;

    try testing.expectEqual(@as(usize, 1), transcript.len);
    try testing.expect(transcript[0].incomplete);
    try testing.expect(transcript[0].author.eql(scene.bo));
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

    const no_room = try bench.refusal(operator, scene.start(second_said, scene.bo, roomy));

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
        const head = try bench.head(scene);

        line.* = (try bench.reply(ann_side, scene.say(head, scene.ann, comptime filled(tag, 20)))).@"node.append".node;
        reply.* = try scene.answer(bench, scene.bo, tight, "0123456789");
    }

    return .{ said, answered };
}

test "the requests of a session grow until a cut and grow again from it" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const said, const answered = try talk(scene, &bench);

    // Each request continues the one before it, node for node.
    for (answered[0..3], [_]usize{ 1, 3, 5 }, [_]u64{ 20, 50, 80 }) |reply, turns, estimate| {
        try testing.expectEqual(turns, reply.turns);
        try testing.expectEqual(@as(u8, 'a'), reply.opens[0]);
        try testing.expect(reply.provenance.first.?.eql(said[0]));
        try testing.expectEqual(estimate, reply.provenance.input.?.estimate);
        try testing.expectEqual(null, reply.provenance.input.?.reported);
    }

    // The cut leaves the kept share, and it lands on a node.
    try testing.expectEqual(@as(usize, 3), answered[3].turns);
    try testing.expectEqual(@as(u8, 'c'), answered[3].opens[0]);
    try testing.expect(answered[3].provenance.first.?.eql(said[2]));
    try testing.expectEqual(@as(u64, 50), answered[3].provenance.input.?.estimate);

    // The next request begins where the cut left the window.
    _ = try bench.reply(ann_side, scene.say(answered[3].node, scene.ann, comptime filled('e', 20)));

    const next = try scene.answer(&bench, scene.bo, tight, "0123456789");

    try testing.expectEqual(@as(usize, 5), next.turns);
    try testing.expectEqual(@as(u8, 'c'), next.opens[0]);
    try testing.expect(next.provenance.first.?.eql(said[2]));
    try testing.expectEqual(@as(u64, 80), next.provenance.input.?.estimate);
}

test "a chat moved back takes the window that its own path records" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const said, const answered = try talk(scene, &bench);

    _ = try bench.reply(ann_side, scene.say(answered[3].node, scene.ann, comptime filled('e', 20)));

    const fifth = try scene.answer(&bench, scene.bo, tight, "0123456789");

    // A branch at Bo's fourth answer begins where that answer's window
    // did. From the root it would hold a hundred and thirty and be cut.
    _ = try bench.reply(operator, .{ .@"chat.move" = .{
        .chat = scene.chat,
        .expect = fifth.node,
        .to = answered[3].node,
    } });

    _ = try bench.reply(ann_side, scene.say(answered[3].node, scene.ann, comptime filled('y', 20)));

    const forked = try scene.answer(&bench, scene.bo, tight, "0123456789");

    try testing.expectEqual(@as(usize, 5), forked.turns);
    try testing.expectEqual(@as(u8, 'c'), forked.opens[0]);
    try testing.expect(forked.provenance.first.?.eql(said[2]));

    // At Bo's second answer nothing was cut yet, and the path from there
    // knows nothing of the cut that came later on the other branch.
    _ = try bench.reply(operator, .{ .@"chat.move" = .{
        .chat = scene.chat,
        .expect = forked.node,
        .to = answered[1].node,
    } });

    _ = try bench.reply(ann_side, scene.say(answered[1].node, scene.ann, comptime filled('x', 20)));

    const branched = try scene.answer(&bench, scene.bo, tight, "0123456789");

    try testing.expectEqual(@as(usize, 5), branched.turns);
    try testing.expectEqual(@as(u8, 'a'), branched.opens[0]);
    try testing.expect(branched.provenance.first.?.eql(said[0]));
    try testing.expectEqual(@as(u64, 80), branched.provenance.input.?.estimate);
}

test "a copy of a generated node is passed over for its window" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const said, const answered = try talk(scene, &bench);
    const again = (try bench.reply(ann_side, scene.say(answered[3].node, scene.ann, comptime filled('e', 20)))).@"node.append".node;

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

    tree.chat(scene.chat).?.chat.head = copy.id;

    // The search goes on past the copy to Bo's fourth answer, whose window
    // began at Ann's third line. A window read off the copy would hold two
    // turns, and one from the root would be cut.
    const next = try scene.answer(&bench, scene.bo, tight, "Hm.");

    try testing.expectEqual(@as(usize, 6), next.turns);
    try testing.expectEqual(@as(u8, 'c'), next.opens[0]);
    try testing.expect(next.provenance.first.?.eql(said[2]));
    try testing.expectEqual(@as(u64, 87), next.provenance.input.?.estimate);
}

test "a window begins where the last request of its own speaker did" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const said, _ = try talk(scene, &bench);

    // Cy has made no request on this path, so hers holds all of it.
    const for_cy = try scene.answer(&bench, scene.cy, roomy, "0123456789");

    try testing.expectEqual(@as(usize, 8), for_cy.turns);
    try testing.expect(for_cy.provenance.first.?.eql(said[0]));

    // Cy's answer is the nearest generated node, and Bo's window still
    // begins where his own last request did.
    const for_bo = try scene.answer(&bench, scene.bo, tight, "0123456789");

    try testing.expectEqual(@as(usize, 5), for_bo.turns);
    try testing.expectEqual(@as(u8, 'c'), for_bo.opens[0]);
    try testing.expect(for_bo.provenance.first.?.eql(said[2]));
    try testing.expectEqual(@as(u64, 70), for_bo.provenance.input.?.estimate);
}

test "the input a provider reported stands for the estimates in the next total" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);

    _ = try bench.reply(ann_side, scene.say(scene.root, scene.ann, comptime filled('a', 20)));

    // The provider took thirty where the estimate was twenty. What it
    // says a second time is dropped.
    const one = try scene.answerReporting(&bench, scene.bo, tight, "0123456789", &.{ 30, 99 });

    try testing.expectEqualDeep(model.Provenance.Input{ .estimate = 20, .reported = 30 }, one.provenance.input.?);

    const second = (try bench.reply(ann_side, scene.say(one.node, scene.ann, comptime filled('b', 20)))).@"node.append".node;

    // Thirty for what the first request held, and thirty estimated since.
    const two = try scene.answerReporting(&bench, scene.bo, tight, "0123456789", &.{75});

    try testing.expectEqual(@as(usize, 3), two.turns);
    try testing.expectEqualDeep(model.Provenance.Input{ .estimate = 60, .reported = 75 }, two.provenance.input.?);

    _ = try bench.reply(ann_side, scene.say(two.node, scene.ann, comptime filled('c', 20)));

    // The estimates alone give eighty, which is within the limit. The
    // seventy-five reported make it a hundred and five, so the request is
    // cut, and what is left is counted in estimates again.
    const three = try scene.answer(&bench, scene.bo, tight, "0123456789");

    try testing.expectEqual(@as(usize, 3), three.turns);
    try testing.expectEqual(@as(u8, 'b'), three.opens[0]);
    try testing.expect(three.provenance.first.?.eql(second));
    try testing.expectEqualDeep(model.Provenance.Input{ .estimate = 50, .reported = null }, three.provenance.input.?);
}

test "a reported input is counted from its node past what the speaker does not see" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);

    // A note that Ann alone sees lies before Bo's answer and after it, so
    // the place of the answer on the path is not its place in what Bo sees.
    const aside: []const model.Part = &.{.{ .visibility = .{ .only = &.{scene.ann} }, .content = .{ .text = "An aside." } }};

    const hello = (try bench.reply(ann_side, scene.say(scene.root, scene.ann, comptime filled('a', 20)))).@"node.append".node;

    _ = try bench.reply(operator, .{ .@"node.append" = .{ .chat = scene.chat, .expect = hello, .author = scene.ann, .parts = aside } });

    const answered = try scene.answerReporting(&bench, scene.bo, tight, "0123456789", &.{30});

    try testing.expectEqual(@as(usize, 1), answered.turns);

    _ = try bench.reply(operator, .{ .@"node.append" = .{ .chat = scene.chat, .expect = answered.node, .author = scene.ann, .parts = aside } });
    _ = try bench.reply(ann_side, scene.say(try bench.head(scene), scene.ann, comptime filled('b', 20)));

    // Thirty reported for Ann's first line, ten for the answer, and twenty
    // for her second line.
    const next = try scene.answer(&bench, scene.bo, tight, "0123456789");

    try testing.expectEqual(@as(usize, 3), next.turns);
    try testing.expectEqual(@as(u64, 60), next.provenance.input.?.estimate);
    try testing.expect(next.provenance.first.?.eql(hello));
}

test "a reported input stays with the node its generation leaves" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const kept = try scene.generate(&bench, scene.bo);

    _ = try bench.report(kept, .{ .input = 40 });
    _ = try bench.report(kept, delta(0, false, "Good mor"));

    const canceled = try bench.send(operator, .{ .@"generation.cancel" = .{ .generation = kept } });
    const node = (try first(canceled, operator, .@"node.added")).@"node.added".node;

    try testing.expect(node.incomplete);
    try testing.expectEqual(@as(?u64, 40), node.provenance.?.input.?.reported);

    // A generation that leaves no node leaves no record of its request.
    const empty = try scene.generate(&bench, scene.bo);

    _ = try bench.report(empty, .{ .input = 40 });

    const done = try bench.report(empty, .finished);

    try testing.expectEqual(@as(usize, 0), done.records.len);
    try testing.expect((try bench.head(scene)).eql(node.id));

    // A report after the end is late and changes nothing.
    const before = bench.kernel.fingerprint();

    _ = try bench.report(empty, .{ .input = 7 });

    try testing.expectEqual(before, bench.kernel.fingerprint());
}

test "a preview names what a generation then sends and changes nothing" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const said, const answered = try talk(scene, &bench);

    _ = try bench.reply(ann_side, scene.say(answered[3].node, scene.ann, comptime filled('e', 20)));
    _ = try bench.reply(ann_side, scene.say(try bench.head(scene), scene.ann, comptime filled('f', 20)));

    // Bo's last window began at Ann's third line and holds a hundred by
    // now, so it is cut down to his last answer and what Ann said since.
    const before = bench.kernel.fingerprint();
    const output = try bench.send(operator, scene.preview(scene.bo, tight));
    const previewed = output.answer.?.reply.@"generation.preview";

    try testing.expectEqual(@as(usize, 0), output.deliveries.len);
    try testing.expectEqual(@as(usize, 0), output.records.len);
    try testing.expectEqual(@as(usize, 0), output.effects.len);
    try testing.expectEqual(before, bench.kernel.fingerprint());

    try testing.expect(answered[3].provenance.first.?.eql(said[2]));
    try testing.expectEqual(@as(u64, 3), previewed.entered);
    try testing.expectEqual(@as(u64, 3), previewed.cut);
    try testing.expectEqual(@as(u64, 50), previewed.total);
    try testing.expectEqual(@as(u64, 90), previewed.limit);
    try testing.expect(previewed.estimated);
    try testing.expect(!previewed.overflows);
    try testing.expect(previewed.first.?.eql(answered[3].node));

    // The reply lies in the arena that the next step takes back.
    const entered = previewed.entered;
    const total = previewed.total;
    const sent = try scene.answer(&bench, scene.bo, tight, "0123456789");

    try testing.expectEqual(entered, sent.turns);
    try testing.expectEqual(total, sent.provenance.input.?.estimate);
    try testing.expect(sent.provenance.first.?.eql(answered[3].node));
}

test "a preview answers for a busy chat and tells of an overflow" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const said = (try bench.reply(ann_side, scene.say(scene.root, scene.ann, comptime filled('a', 20)))).@"node.append".node;

    _ = try scene.generate(&bench, scene.bo);

    const whole = (try bench.reply(operator, scene.preview(scene.cy, roomy))).@"generation.preview";

    try testing.expectEqual(@as(u64, 1), whole.entered);
    try testing.expectEqual(@as(u64, 0), whole.cut);
    try testing.expectEqual(@as(u64, 20), whole.total);
    try testing.expect(whole.first.?.eql(said));

    // A rest of ten tokens, of which one is held back.
    const small = (try bench.reply(operator, scene.preview(scene.cy, .{ .window = 20, .reserve = 10 }))).@"generation.preview";

    try testing.expect(small.overflows);
    try testing.expectEqual(@as(u64, 9), small.limit);
    try testing.expectEqual(@as(u64, 20), small.total);
    try testing.expect(small.first.?.eql(said));
}

test "a last node larger than the limit ends the generation before any call" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const said = (try bench.reply(ann_side, scene.say(scene.root, scene.ann, comptime filled('a', 20)))).@"node.append".node;
    const before = bench.kernel.fingerprint();

    // A rest of ten tokens, of which one is held back.
    const output = try bench.send(operator, scene.start(said, scene.bo, .{ .window = 20, .reserve = 10 }));
    const started = (try first(output, operator, .@"generation.started")).@"generation.started";
    const failed = (try first(output, ann_side, .@"generation.failed")).@"generation.failed";

    try testing.expect(output.answer.?.reply.@"generation.start".generation.eql(started.generation));
    try testing.expect(failed.generation.eql(started.generation));
    try testing.expectEqual(.context_overflow, failed.category);
    try testing.expectEqual(null, failed.node);
    try testing.expectEqual(@as(usize, 0), output.effects.len);
    try testing.expectEqual(@as(usize, 0), output.records.len);
    try testing.expectEqual(before, bench.kernel.fingerprint());

    // The chat is free, and a budget that holds the node is taken.
    const fits = try bench.send(operator, scene.start(said, scene.bo, .{ .window = 33, .reserve = 10 }));

    try testing.expectEqual(@as(usize, 1), fits.effects[0].generate.transcript.len);
}

test "what a format adds to a request is counted, and alone can be more than the limit" {
    var bench: Bench = .init();
    defer bench.deinit();

    bench.kernel.measure.added = .{ .tokens = 5, .exact = false };

    const scene = try Scene.set(&bench);

    // A rest of four tokens does not hold the five that the format adds,
    // though no node enters.
    const narrow: model.Budget = .{ .window = 14, .reserve = 10 };
    const empty = (try bench.reply(operator, scene.preview(scene.bo, narrow))).@"generation.preview";

    try testing.expect(empty.overflows);
    try testing.expectEqual(null, empty.first);
    try testing.expectEqual(@as(u64, 0), empty.entered);
    try testing.expectEqual(@as(u64, 5), empty.total);

    const output = try bench.send(operator, scene.start(scene.root, scene.bo, narrow));
    const failed = (try first(output, operator, .@"generation.failed")).@"generation.failed";

    try testing.expectEqual(.context_overflow, failed.category);
    try testing.expectEqual(@as(usize, 0), output.effects.len);

    // A request that fits records its count with what the format adds.
    _ = try bench.reply(ann_side, scene.say(scene.root, scene.ann, comptime filled('a', 20)));

    const whole = (try bench.reply(operator, scene.preview(scene.bo, roomy))).@"generation.preview";

    try testing.expectEqual(@as(u64, 25), whole.total);
    try testing.expect(whole.estimated);

    const sent = try scene.answer(&bench, scene.bo, roomy, "0123456789");

    try testing.expectEqual(@as(u64, 25), sent.provenance.input.?.estimate);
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

    try testing.expectEqual(@as(usize, 0), alone.turns);
    try testing.expectEqual(null, alone.provenance.first);
    try testing.expectEqual(@as(u64, 0), alone.provenance.input.?.estimate);

    // A request that held no node recorded none, and the next one begins
    // at the first node its speaker sees.
    const next = try scene.answer(&bench, scene.cy, roomy, "Hello?");

    try testing.expectEqual(@as(usize, 1), next.turns);
    try testing.expectEqualStrings("Anyone?", next.opens);
    try testing.expect(next.provenance.first.?.eql(alone.node));
}

test "a node costs each speaker what that speaker sees of it" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);

    const spoken = (try bench.reply(operator, .{ .@"node.append" = .{
        .chat = scene.chat,
        .expect = scene.root,
        .author = scene.bo,
        .parts = &.{
            .{ .visibility = .{ .only = &.{scene.bo} }, .content = .{ .text = "She is early." } },
            .{ .visibility = .all, .content = .{ .text = "Good morning." } },
        },
    } })).@"node.append".node;

    const for_cy = try scene.answer(&bench, scene.cy, roomy, "Morning.");

    try testing.expectEqual(@as(u64, 13), for_cy.provenance.input.?.estimate);

    _ = try bench.reply(operator, .{ .@"chat.move" = .{ .chat = scene.chat, .expect = for_cy.node, .to = spoken } });

    const for_bo = try scene.answer(&bench, scene.bo, roomy, "Well.");

    try testing.expectEqual(@as(u64, 26), for_bo.provenance.input.?.estimate);
}

test "what a provenance tells of its request reaches an operator and not another participant" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const said = (try bench.reply(ann_side, scene.say(scene.root, scene.ann, "Hello."))).@"node.append".node;
    const generation = try scene.generate(&bench, scene.bo);

    _ = try bench.report(generation, delta(0, false, "Hi."));

    const done = try bench.report(generation, .finished);

    const whole: model.Provenance = .{ .assembler = 1, .first = said, .input = .{ .estimate = 6, .reported = null } };
    const without: model.Provenance = .{ .assembler = 1, .first = null, .input = null };

    try testing.expectEqualDeep(whole, (try first(done, operator, .@"node.added")).@"node.added".node.provenance.?);
    try testing.expectEqualDeep(whole, done.records[0].body.@"node.added".node.provenance.?);
    try testing.expectEqualDeep(without, (try first(done, ann_side, .@"node.added")).@"node.added".node.provenance.?);
    try testing.expectEqualDeep(without, (try first(done, cy_side, .@"node.added")).@"node.added".node.provenance.?);

    // A read projects it as an event does.
    const read: Command = .{ .@"chat.read" = .{ .chat = scene.chat, .limit = 1 } };

    try testing.expectEqualDeep(whole, (try bench.reply(operator, read)).@"chat.read".nodes[0].provenance.?);
    try testing.expectEqualDeep(without, (try bench.reply(cy_side, read)).@"chat.read".nodes[0].provenance.?);
}
