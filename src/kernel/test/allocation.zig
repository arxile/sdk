// SPDX-License-Identifier: MPL-2.0

//! A step that fails leaves the state as it was. The test places a failure
//! at every allocation of every step in turn, first among the allocations
//! of the step and then among those of the state.

const std = @import("std");
const effects = @import("effects");
const protocol = @import("protocol");

const kernel_zig = @import("../kernel.zig");

const Command = protocol.command.Command;
const ConnectionId = kernel_zig.ConnectionId;
const GenerationId = protocol.id.GenerationId;
const Input = kernel_zig.Input;
const NodeId = protocol.id.NodeId;
const Output = kernel_zig.Output;
const testing = std.testing;

const never = std.math.maxInt(usize);

const operator: ConnectionId = @fromBackingInt(1);
const ann_side: ConnectionId = @fromBackingInt(2);

/// Which allocator the failures are placed in.
const Sweep = enum { none, step, state };

/// A text long enough that a copy of it left behind shows in the size of
/// an arena.
const long: [1 << 16]u8 = @splat('a');

/// A token to a byte of text.
const measure = @import("scenes.zig").byByte;

/// Holds everything the scenario says.
const roomy: protocol.model.Budget = .{ .window = 1 << 20, .reserve = 1 << 10 };

const Rig = struct {
    /// The kernel allocates its state from this one.
    state: testing.FailingAllocator,
    kernel: kernel_zig.Kernel,
    arena: std.heap.ArenaAllocator,
    sweep: Sweep,
    now: i64 = 1_700_000_000_000,
    tick: u8 = 0,
    head: NodeId = undefined,

    /// The kernel keeps a pointer to `state`, so the rig is set up where
    /// it stands.
    fn setUp(rig: *Rig, sweep: Sweep) void {
        rig.* = .{
            .state = .init(testing.allocator, .{}),
            .kernel = undefined,
            .arena = .init(testing.allocator),
            .sweep = sweep,
        };

        rig.kernel = .init(rig.state.allocator(), .{}, .{ .turn = measure, .added = .nothing });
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
                .entropy = @splat(rig.tick),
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
        const output = try rig.settle(.{ .command = .{ .connection = connection, .command = sent } });

        return output.answer.?.reply;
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

    const finished = (try rig.command(operator, .{ .@"generation.start" = .{
        .chat = chat,
        .expect = rig.head,
        .as = bo,
        .budget = roomy,
    } })).@"generation.start".generation;

    try rig.report(finished, .{ .input = 16 << 10 });
    try rig.report(finished, .{ .delta = .{ .part = 0, .hidden = true, .text = "She is early." } });
    try rig.report(finished, .{ .delta = .{ .part = 1, .hidden = false, .text = "Good " } });
    try rig.report(finished, .{ .delta = .{ .part = 1, .hidden = false, .text = &long } });
    try rig.report(finished, .finished);

    const canceled = (try rig.command(operator, .{ .@"generation.start" = .{
        .chat = chat,
        .expect = rig.head,
        .as = bo,
        .budget = roomy,
    } })).@"generation.start".generation;

    try rig.report(canceled, .{ .delta = .{ .part = 0, .hidden = false, .text = "And " } });

    _ = try rig.command(operator, .{ .@"generation.cancel" = .{ .generation = canceled } });

    const failed = (try rig.command(operator, .{ .@"generation.start" = .{
        .chat = chat,
        .expect = rig.head,
        .as = bo,
        .budget = roomy,
    } })).@"generation.start".generation;

    try rig.report(failed, .{ .delta = .{ .part = 0, .hidden = false, .text = "So " } });
    try rig.report(failed, .{ .failed = .unavailable });

    // A window that holds the two short nodes at the head and neither of
    // the long ones before them, so the request is cut.
    const cut = try rig.settle(.{ .command = .{ .connection = operator, .command = .{ .@"generation.start" = .{
        .chat = chat,
        .expect = rig.head,
        .as = bo,
        .budget = .{ .window = long.len, .reserve = 16 },
    } } } });

    try testing.expectEqual(2, cut.effects[0].generate.transcript.len);

    _ = try rig.command(operator, .{ .@"generation.cancel" = .{
        .generation = cut.answer.?.reply.@"generation.start".generation,
    } });

    const previewed = (try rig.command(operator, .{ .@"generation.preview" = .{
        .chat = chat,
        .as = bo,
        .budget = .{ .window = long.len, .reserve = 16 },
    } })).@"generation.preview";

    try testing.expectEqual(2, previewed.entered);

    // A window that does not hold the node at the head.
    const overflowed = try rig.settle(.{ .command = .{ .connection = operator, .command = .{ .@"generation.start" = .{
        .chat = chat,
        .expect = rig.head,
        .as = bo,
        .budget = .{ .window = 2, .reserve = 1 },
    } } } });

    try testing.expectEqual(0, overflowed.effects.len);

    _ = try rig.command(operator, .{ .@"chat.move" = .{ .chat = chat, .expect = rig.head, .to = created.root } });
    _ = try rig.settle(.{ .closed = ann_side });

    const capacity = rig.kernel.trees.values()[0].arena.queryCapacity();

    // The tree goes while a generation runs in it.
    _ = try rig.command(operator, .{ .@"generation.start" = .{
        .chat = chat,
        .expect = created.root,
        .as = bo,
        .budget = roomy,
    } });

    _ = try rig.settle(.{ .dropped = created.tree });

    try testing.expectEqual(0, rig.kernel.trees.count());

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

    return capacity;
}

test "a failure among the allocations of a step leaves the state as it was" {
    _ = try scenario(.step);
}

test "a failure among the allocations of the state leaves it as it was" {
    _ = try scenario(.state);
}

test "a step that fails leaves nothing behind in the arena of its tree" {
    const untroubled = try scenario(.none);

    try testing.expectEqual(untroubled, try scenario(.step));
    try testing.expectEqual(untroubled, try scenario(.state));
}
