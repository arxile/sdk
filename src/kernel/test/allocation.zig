// SPDX-License-Identifier: MPL-2.0

//! A step that fails leaves the state as it was, and nothing behind in the
//! arena of its tree. A failure is placed at every allocation of every step
//! in turn, first among the allocations of the step and then among those of
//! the state.

const std = @import("std");
const effects = @import("effects");
const protocol = @import("protocol");

const kernel_zig = @import("../kernel.zig");
const scenes = @import("scenes.zig");
const step_zig = @import("../step.zig");

const Command = protocol.command.Command;
const ConnectionId = kernel_zig.ConnectionId;
const GenerationId = protocol.id.GenerationId;
const Input = kernel_zig.Input;
const NodeId = protocol.id.NodeId;
const Output = kernel_zig.Output;
const ann_side = scenes.ann_side;
const book = scenes.book;
const card = scenes.card;
const operator = scenes.operator;
const parameters = scenes.parameters;
const prompt = scenes.prompt;
const testing = std.testing;

const never: usize = std.math.maxInt(usize);

/// Which allocator the failures are placed in.
const Sweep = enum { none, step, state };

/// A text long enough that a copy of it left behind shows in the size of
/// an arena.
const long: [1 << 16]u8 = @splat('a');

/// What a generation reads of what Bo is bound to.
const bodies = [_]Input.Read{
    .{ .reference = card, .found = .{ .body = &.{ .card = .{
        .nickname = "Bobby",
        .description = "{{char}} is tall.",
        .examples = &.{.{ .text = "{{char}}: Hm." }},
        .instructions = .{ .before = "First. {{original}}", .after = "Last." },
        .note = .{ .text = "It rains.", .depth = 1 },
    } } } },
    .{ .reference = parameters, .found = .{ .body = &.{ .parameters = .{ .stop = &.{"\n{{user}}:"} } } } },
    .{ .reference = prompt, .found = .{ .body = &.{ .prompt = .{
        .parts = &.{
            .{ .what = .{ .text = .{ .text = "At {{time}} {{reverse:{{random:a,b}}}}.", .gives_way = .before } } },
            .{ .what = .{ .slot = .description } },
            .{ .what = .{ .slot = .examples } },
            .{ .what = .{ .slot = .history } },
            .{ .what = .{ .text = .{ .text = "{{roll:6}} {{description}}" } }, .depth = 2 },
        },
        .phrases = .{ .next = "Again, {{char}}." },
    } } } },
};

const Rig = struct {
    /// The kernel allocates its state from this one.
    state: testing.FailingAllocator,
    kernel: kernel_zig.Kernel,
    arena: std.heap.ArenaAllocator,
    sweep: Sweep,
    now: i64 = scenes.began,
    tick: u8 = 0,
    head: NodeId = undefined,
    /// The commands whose steps met the failures.
    given: std.EnumSet(protocol.command.Name) = .empty,

    /// The kernel keeps a pointer to `state`, so the rig is set up where
    /// it stands.
    fn setUp(rig: *Rig, sweep: Sweep) void {
        rig.* = .{
            .state = .init(testing.allocator, .{}),
            .kernel = undefined,
            .arena = .init(testing.allocator),
            .sweep = sweep,
        };

        rig.kernel = .init(rig.state.allocator(), .{});
    }

    fn tearDown(rig: *Rig) void {
        rig.kernel.deinit();
        rig.arena.deinit();
    }

    /// Feeds one input again and again, with the failure one allocation
    /// later each time, until the input goes through.
    fn settle(rig: *Rig, what: Input.What) !Output {
        rig.now += 1;
        rig.tick +%= 1;

        var index: usize = 0;

        while (true) : (index += 1) {
            _ = rig.arena.reset(.retain_capacity);

            var for_step: testing.FailingAllocator = .init(rig.arena.allocator(), .{
                .fail_index = if (rig.sweep == .step) index else never,
            });

            rig.state.alloc_index = 0;
            rig.state.has_induced_failure = false;
            rig.state.fail_index = if (rig.sweep == .state) index else never;

            const before = rig.kernel.fingerprint();

            const output = rig.kernel.step(for_step.allocator(), .{
                .now = rig.now,
                .offset = 0,
                .entropy = @splat(rig.tick),
                .carrier = scenes.carrier,
                .what = what,
            }) catch |err| {
                try testing.expectEqual(error.OutOfMemory, err);
                try testing.expectEqual(before, rig.kernel.fingerprint());

                continue;
            };

            // A step that went through met no failure, so none was swallowed.
            try testing.expect(!for_step.has_induced_failure);
            try testing.expect(!rig.state.has_induced_failure);

            rig.state.fail_index = never;

            for (output.records) |record| {
                if (record.body == .@"chat.moved") rig.head = record.body.@"chat.moved".head;
            }

            return output;
        }
    }

    fn command(rig: *Rig, connection: ConnectionId, sent: Command) !protocol.command.Reply {
        return (try rig.ask(connection, sent)).answer.?.reply;
    }

    /// Gives a command, and once more with the bodies it asks for.
    fn ask(rig: *Rig, connection: ConnectionId, sent: Command) !Output {
        rig.given.insert(sent);

        const output = try rig.settle(.{ .command = .{ .connection = connection, .command = sent } });

        return if (output.answer.? == .unread) rig.settle(.{ .command = .{ .connection = connection, .command = sent, .read = &bodies } }) else output;
    }

    /// Binds `speaker` to the book, the card, the prompt, the parameters,
    /// and `budget`.
    fn bind(rig: *Rig, chat: protocol.id.ChatId, speaker: protocol.id.ParticipantId, budget: protocol.model.Budget) !void {
        const held = rig.kernel.trees.values()[0].chats.get(chat).?.bindings.get(speaker);

        _ = try rig.command(operator, .{ .@"chat.bind" = .{
            .chat = chat,
            .participant = speaker,
            .expect = if (held) |bound| bound.value.seq else null,
            .binding = .{ .character = .{ .card = card, .lorebooks = &.{book}, .prompt = prompt, .parameters = parameters, .budget = budget } },
        } });
    }

    /// Starts a generation of `speaker` at the head of `chat`.
    fn start(rig: *Rig, chat: protocol.id.ChatId, speaker: protocol.id.ParticipantId) !Output {
        return rig.ask(operator, .{ .@"generation.start" = .{ .chat = chat, .expect = rig.head, .as = speaker } });
    }

    fn generate(rig: *Rig, chat: protocol.id.ChatId, speaker: protocol.id.ParticipantId) !GenerationId {
        return (try rig.start(chat, speaker)).answer.?.reply.@"generation.start".generation;
    }

    fn report(rig: *Rig, generation: GenerationId, item: effects.Item) !void {
        _ = try rig.settle(.{ .effect = .{ .generation = generation, .item = item } });
    }
};

/// Runs the scenario and returns the capacity of the arena of its tree.
fn scenario(sweep: Sweep) !usize {
    var rig: Rig = undefined;

    rig.setUp(sweep);
    defer rig.tearDown();

    _ = try rig.settle(.{ .opened = .{ .connection = operator, .role = .operator } });
    _ = try rig.command(operator, .{ .hello = .{ .versions = &.{protocol.version} } });

    const created = (try rig.command(operator, .{ .@"tree.create" = .{
        .participants = &.{
            .{ .kind = .human, .name = "Ann" },
            .{ .kind = .character, .name = "Bo" },
        },
        .chat = "main",
    } })).@"tree.create";

    const chat = created.chat;
    const ann = created.participants[0];
    const bo = created.participants[1];

    rig.head = created.root;

    _ = try rig.settle(.{ .opened = .{ .connection = ann_side, .role = .{ .participant = ann } } });
    _ = try rig.command(ann_side, .{ .hello = .{ .versions = &.{protocol.version} } });

    _ = try rig.command(ann_side, .{ .@"node.append" = .{
        .chat = chat,
        .expect = rig.head,
        .author = ann,
        .parts = &.{.{ .visibility = .all, .content = .{ .text = &long } }},
    } });

    _ = try rig.command(operator, .{ .@"chat.read" = .{ .chat = chat, .limit = 10 } });
    _ = try rig.command(operator, .{ .@"tree.read" = .{ .tree = created.tree } });
    _ = try rig.command(operator, .{ .@"tree.open" = .{ .tree = created.tree } });

    // What the storage answers.
    _ = try rig.ask(operator, .{ .@"tree.list" = .{} });
    _ = try rig.ask(operator, .{ .@"definition.list" = .{} });
    _ = try rig.ask(operator, .{ .@"definition.read" = .{ .definition = card.definition } });

    for ([_]struct { protocol.definition.Kind, protocol.model.Reference }{ .{ .lorebook, book }, .{ .card, card }, .{ .parameters, parameters }, .{ .prompt, prompt } }) |one| {
        const kind, const reference = one;

        try rig.kernel.know(reference.definition, kind, &.{.{ .id = reference.version, .parent = null, .created = 1, .name = "Rain" }});
    }

    try rig.bind(chat, bo, scenes.roomy);

    // Bo greets by the name on its card, which has to be read for that.
    _ = try rig.command(operator, .{ .@"node.append" = .{
        .chat = chat,
        .expect = rig.head,
        .author = bo,
        .parts = &.{.{ .visibility = .all, .content = .{ .text = "{{char}} nods at {{user}}." } }},
    } });

    const finished = try rig.generate(chat, bo);

    // A token for four bytes of what Ann said.
    try rig.report(finished, .{ .input = long.len / 4 });
    try rig.report(finished, .{ .delta = .{ .part = 0, .hidden = true, .text = "She is early." } });
    try rig.report(finished, .{ .delta = .{ .part = 1, .hidden = false, .text = "Good " } });
    try rig.report(finished, .{ .delta = .{ .part = 1, .hidden = false, .text = &long } });
    try rig.report(finished, .finished);

    const canceled = try rig.generate(chat, bo);

    try rig.report(canceled, .{ .delta = .{ .part = 0, .hidden = false, .text = "And " } });

    _ = try rig.command(operator, .{ .@"generation.cancel" = .{ .generation = canceled } });

    const failed = try rig.generate(chat, bo);

    try rig.report(failed, .{ .delta = .{ .part = 0, .hidden = false, .text = "So " } });
    try rig.report(failed, .{ .failed = .unavailable });

    // A window that holds the two short nodes at the head and neither of
    // the long ones before them, so the request is cut.
    try rig.bind(chat, bo, .{ .window = long.len, .reserve = 16 });

    const cut = try rig.start(chat, bo);

    try testing.expectEqual(2, cut.effects[0].generate.transcript.len);

    _ = try rig.command(operator, .{ .@"generation.cancel" = .{
        .generation = cut.answer.?.reply.@"generation.start".generation,
    } });

    const previewed = (try rig.command(operator, .{ .@"generation.preview" = .{
        .chat = chat,
        .as = bo,
    } })).@"generation.preview";

    try testing.expectEqual(2, previewed.entered);

    // A window that does not hold the node at the head.
    try rig.bind(chat, bo, .{ .window = 2, .reserve = 1 });

    const overflowed = try rig.start(chat, bo);

    try testing.expectEqual(0, overflowed.effects.len);

    try rig.bind(chat, bo, scenes.roomy);

    _ = try rig.command(operator, .{ .@"chat.move" = .{ .chat = chat, .expect = rig.head, .to = created.root } });
    _ = try rig.settle(.{ .closed = ann_side });

    const capacity = rig.kernel.trees.values()[0].arena.queryCapacity();

    // The tree goes while a generation runs in it.
    _ = try rig.generate(chat, bo);
    _ = try rig.settle(.{ .dropped = created.tree });

    try testing.expectEqual(0, rig.kernel.trees.count());

    for ([_]protocol.model.Reference{ book, card, parameters, prompt }) |reference| rig.kernel.forget(reference.definition);

    // A definition with an element to name gets a second version, loses
    // the first, and goes.
    const body: protocol.definition.Body = .{ .card = .{ .greetings = &.{.{ .text = "Hello." }} } };

    const first = (try rig.command(operator, .{ .@"definition.put" = .{ .name = "Bo", .body = body } })).@"definition.put";

    _ = try rig.command(operator, .{ .@"definition.put" = .{
        .definition = first.definition,
        .expect = first.version,
        .name = "Bo",
        .body = body,
    } });

    _ = try rig.command(operator, .{ .@"definition.delete" = .{ .definition = first.definition, .version = first.version } });
    _ = try rig.command(operator, .{ .@"definition.delete" = .{ .definition = first.definition } });

    try testing.expectEqual(0, rig.kernel.definitions.count());

    for (std.enums.values(protocol.command.Name)) |name| {
        errdefer std.debug.print("no failure is placed in a step of {t}\n", .{name});

        try testing.expect(rig.given.contains(name));
    }

    return capacity;
}

test "a step that fails leaves the state as it was, and nothing behind in the arena of its tree" {
    const untroubled = try scenario(.none);

    // The failures fall among the allocations of the step, and then among
    // those of the state.
    try testing.expectEqual(untroubled, try scenario(.step));
    try testing.expectEqual(untroubled, try scenario(.state));
}

test "a composed node that is discarded leaves the arena of its tree where it was" {
    var bench: scenes.Bench = .init();
    defer bench.deinit();

    const scene = try scenes.Scene.set(&bench);

    var work: step_zig.Step = .init(&bench.kernel, bench.arena.allocator(), .{
        .now = bench.now,
        .offset = bench.offset,
        .entropy = @splat(0),
        .carrier = scenes.carrier,
        .what = .{ .dropped = scene.tree },
    });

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
