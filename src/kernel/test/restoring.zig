// SPDX-License-Identifier: MPL-2.0

//! A tree that leaves the state and comes back from its records, as it
//! does between two runs and after a change that the storage did not take.

const std = @import("std");
const protocol = @import("protocol");

const Restore = @import("../state/restore.zig").Restore;
const kernel_zig = @import("../kernel.zig");
const scenes = @import("scenes.zig");

const Allocator = std.mem.Allocator;
const Bench = scenes.Bench;
const Body = protocol.event.Body;
const ChatId = protocol.id.ChatId;
const Event = protocol.event.Event;
const NodeId = protocol.id.NodeId;
const ParticipantId = protocol.id.ParticipantId;
const Scene = scenes.Scene;
const TreeId = protocol.id.TreeId;
const ann_side = scenes.ann_side;
const cy_side = scenes.cy_side;
const delta = scenes.delta;
const model = protocol.model;
const operator = scenes.operator;
const testing = std.testing;

/// Brings the tree of `steps` into `kernel`.
fn restoreInto(kernel: *kernel_zig.Kernel, id: TreeId, steps: []const []const Event) Restore.Error!void {
    var restore: Restore = .init(kernel, id);
    defer restore.deinit();

    for (steps) |records| try restore.take(records);

    try restore.complete();
    try restore.commit();
}

/// A session that leaves one of everything a record can hold: a hidden
/// part, a reported input, a reply cut short and one that goes on in it, a
/// branch, a binding in the place of another, and a head that does not lie
/// on the last node.
fn play(bench: *Bench, scene: Scene) !void {
    const book: model.Reference = .{ .definition = .{ .bytes = @splat(1) }, .version = .{ .bytes = @splat(2) } };

    try bench.kernel.know(book.definition, .lorebook, &.{.{ .id = book.version, .parent = null, .created = 1, .name = "Rain" }});

    _ = try bench.reply(operator, scene.bind(scene.ann, null, .{ .human = .{ .lorebooks = &.{book} } }));
    _ = try bench.reply(operator, scene.bind(scene.bo, (try scene.bound(bench, scene.bo)).seq, .{
        .character = .{ .lorebooks = &.{book}, .budget = scenes.roomy },
    }));

    const hello = try scene.annSays(bench, "Hello.");
    const finished = try scene.generate(bench, scene.bo);

    _ = try bench.report(finished, .{ .input = 17 });
    _ = try bench.report(finished, delta(0, .hidden, "She is early."));
    _ = try bench.report(finished, delta(1, .open, "Good morning."));
    _ = try bench.report(finished, .finished);

    const canceled = try scene.generate(bench, scene.cy);

    _ = try bench.report(canceled, delta(0, .open, "And "));
    _ = try bench.reply(operator, .{ .@"generation.cancel" = .{ .generation = canceled } });

    const cut = try bench.head(scene);
    const resumed = try scene.generate(bench, scene.cy);

    bench.kernel.resumed(resumed, cut);

    _ = try bench.report(resumed, delta(0, .open, "so it rains."));
    _ = try bench.report(resumed, .finished);

    _ = try bench.reply(operator, .{ .@"chat.move" = .{ .chat = scene.chat, .expect = try bench.head(scene), .to = hello } });
    _ = try scene.annSays(bench, "Anyone?");
    _ = try bench.reply(operator, .{ .@"chat.move" = .{ .chat = scene.chat, .expect = try bench.head(scene), .to = hello } });
}

test "a tree read back is the tree that was written" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);

    try play(&bench, scene);

    var again: Bench = .init();
    defer again.deinit();

    try again.connect(operator, .operator);
    try again.connect(ann_side, .{ .participant = scene.ann });
    try again.connect(cy_side, .{ .participant = scene.cy });
    try restoreInto(&again.kernel, scene.tree, bench.stored.items);

    // What the state knows of a definition is no part of a tree.
    for (bench.kernel.definitions.keys()) |id| {
        try again.kernel.know(id, .lorebook, &.{.{ .id = .{ .bytes = @splat(2) }, .parent = null, .created = 1, .name = "Rain" }});
    }

    try testing.expectEqual(bench.kernel.fingerprint(), again.kernel.fingerprint());

    // And it goes on as the one that was never away.
    again.now = bench.now;
    again.tick = bench.tick;

    for ([_]*Bench{ &bench, &again }) |each| {
        const generation = try scene.generate(each, scene.bo);

        _ = try each.report(generation, delta(0, .open, "Good evening."));
        _ = try each.report(generation, .finished);
    }

    try testing.expectEqual(bench.kernel.fingerprint(), again.kernel.fingerprint());
}

test "a failure among the allocations of a restore leaves nothing of the tree" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);

    try play(&bench, scene);

    const attempt = struct {
        fn attempt(gpa: Allocator, id: TreeId, steps: []const []const Event) !void {
            var kernel: kernel_zig.Kernel = .init(gpa, .{});
            defer kernel.deinit();

            const before = kernel.fingerprint();

            restoreInto(&kernel, id, steps) catch |err| {
                try testing.expectEqual(before, kernel.fingerprint());

                return err;
            };
        }
    }.attempt;

    try testing.checkAllAllocationFailures(testing.allocator, attempt, .{ scene.tree, bench.stored.items });
}

const tree_id: TreeId = .{ .bytes = @splat(0x10) };
const root_id: NodeId = .{ .bytes = @splat(0x20) };
const node_id: NodeId = .{ .bytes = @splat(0x21) };
const chat_id: ChatId = .{ .bytes = @splat(0x30) };
const ann: ParticipantId = .{ .bytes = @splat(0x40) };
const bo: ParticipantId = .{ .bytes = @splat(0x41) };
const cy: ParticipantId = .{ .bytes = @splat(0x42) };

/// Ids that no record of the tree brings.
const strange_node: NodeId = .{ .bytes = @splat(0xee) };
const strange_chat: ChatId = .{ .bytes = @splat(0xee) };
const stranger: ParticipantId = .{ .bytes = @splat(0xee) };

const root: model.Node = .{
    .id = root_id,
    .parent = null,
    .author = null,
    .parts = &.{},
    .created = 1,
    .origin = .plain,
    .incomplete = false,
};

const said: model.Node = .{
    .id = node_id,
    .parent = root_id,
    .author = bo,
    .parts = &.{.{ .visibility = .all, .content = .{ .text = "Hello." } }},
    .created = 2,
    .origin = .plain,
    .incomplete = false,
};

const both: []const model.Participant = &.{
    .{ .id = ann, .kind = .human, .name = "Ann" },
    .{ .id = bo, .kind = .character, .name = "Bo" },
};

const created: Body = .{ .@"tree.created" = .{ .participants = both, .root = root } };
const chatted: Body = .{ .@"chat.created" = .{ .chat = .{ .id = chat_id, .name = "main", .head = root_id } } };
const added: Body = .{ .@"node.added" = .{ .node = said } };
const bound: Body = .{ .@"chat.bound" = .{ .chat = chat_id, .participant = ann, .binding = .{ .human = .{} } } };
const moved: Body = .{ .@"chat.moved" = .{ .chat = chat_id, .head = node_id } };

/// `said` with other values in the fields that `changes` names.
fn otherwise(comptime changes: anytype) Body {
    var node = said;

    inline for (@typeInfo(@TypeOf(changes)).@"struct".field_names) |name| @field(node, name) = @field(changes, name);

    return .{ .@"node.added" = .{ .node = node } };
}

/// `said` as a generation of Bo adds it, with `changes` in how it was made.
fn by(comptime changes: anytype) Body {
    var node = said;

    node.provenance = .{ .assembler = 1, .first = root_id, .input = null };

    inline for (@typeInfo(@TypeOf(changes)).@"struct".field_names) |name| @field(node.provenance.?, name) = @field(changes, name);

    return .{ .@"node.added" = .{ .node = node } };
}

/// A reply of Bo that goes on in the one of `node`, and lies under it.
fn resuming(node: NodeId) Body {
    var reply = said;

    reply.id = .{ .bytes = @splat(0x22) };
    reply.parent = node;
    reply.provenance = .{ .assembler = 1, .resumes = node, .first = root_id, .input = null };

    return .{ .@"node.added" = .{ .node = reply } };
}

/// `root` with other values in the fields that `changes` names.
fn rooted(comptime changes: anytype) Body {
    var node = root;

    inline for (@typeInfo(@TypeOf(changes)).@"struct".field_names) |name| @field(node, name) = @field(changes, name);

    return .{ .@"tree.created" = .{ .participants = both, .root = node } };
}

fn peopled(participants: []const model.Participant) Body {
    return .{ .@"tree.created" = .{ .participants = participants, .root = root } };
}

fn chatNamed(name: []const u8) Body {
    return .{ .@"chat.created" = .{ .chat = .{ .id = chat_id, .name = name, .head = root_id } } };
}

/// The chat as one that begins with `bindings`.
fn chatWith(bindings: ?[]const model.Bound) Body {
    return .{ .@"chat.created" = .{ .chat = .{ .id = chat_id, .name = "main", .head = root_id, .bindings = bindings } } };
}

fn binding(participant: ?ParticipantId, set: ?model.Binding) Body {
    return .{ .@"chat.bound" = .{ .chat = chat_id, .participant = participant, .binding = set } };
}

/// Restores a tree whose records hold `bodies`, numbered from one.
fn restoreBodies(kernel: *kernel_zig.Kernel, bodies: []const Body) Restore.Error!void {
    var restore: Restore = .init(kernel, tree_id);
    defer restore.deinit();

    for (bodies, 1..) |body, seq| try restore.take(&.{.{ .tree = tree_id, .seq = seq, .body = body }});

    try restore.complete();
    try restore.commit();
}

fn text(comptime value: []const u8, visibility: model.Visibility) []const model.Part {
    return &.{.{ .visibility = visibility, .content = .{ .text = value } }};
}

test "records that no kernel wrote are refused and leave the state as it was" {
    var bench: Bench = .init();
    defer bench.deinit();

    const before = bench.kernel.fingerprint();
    const made: model.Provenance = .{ .assembler = 1, .first = root_id, .input = null };

    const cases = [_][]const Body{
        // The tree itself.
        &.{},
        &.{created},
        &.{chatted},
        &.{ created, created, chatted },
        &.{ rooted(.{ .parent = node_id }), chatted },
        &.{ rooted(.{ .author = ann }), chatted },
        &.{ rooted(.{ .parts = said.parts }), chatted },
        &.{ rooted(.{ .origin = model.Origin{ .copy_of = root_id } }), chatted },
        &.{ rooted(.{ .incomplete = true }), chatted },
        &.{ rooted(.{ .provenance = made }), chatted },

        // Its participants.
        &.{ peopled(&.{}), chatted },
        &.{ peopled(&.{ both[0], both[0] }), chatted },
        &.{ peopled(&.{.{ .id = ann, .kind = .human, .name = "" }}), chatted },
        &.{ peopled(&.{.{ .id = ann, .kind = .human, .name = "\xff" }}), chatted },

        // Its chats.
        &.{ created, chatted, chatted },
        &.{ created, chatNamed("") },
        &.{ created, chatNamed("\xff") },
        &.{ created, .{ .@"chat.created" = .{ .chat = .{ .id = chat_id, .name = "main", .head = strange_node } } } },
        &.{ created, chatted, moved },
        &.{ created, chatted, added, .{ .@"chat.moved" = .{ .chat = strange_chat, .head = node_id } } },

        // What its participants are bound to. The chat is the second record.
        &.{ created, chatWith(null) },
        &.{ created, chatWith(&.{.{ .participant = stranger, .seq = 1, .binding = .{ .human = .{} } }}) },
        &.{ created, chatWith(&.{.{ .participant = ann, .seq = 3, .binding = .{ .human = .{} } }}) },
        &.{ created, chatWith(&.{
            .{ .participant = ann, .seq = 1, .binding = .{ .human = .{} } },
            .{ .participant = ann, .seq = 2, .binding = .{ .human = .{} } },
        }) },
        &.{ created, chatted, binding(null, .{ .human = .{} }) },
        &.{ created, chatted, binding(ann, null) },
        &.{ created, chatted, binding(stranger, .{ .human = .{} }) },
        &.{ created, chatted, binding(bo, .{ .human = .{} }) },
        &.{ created, chatted, binding(bo, .{ .character = .{ .budget = .{ .window = 8, .reserve = 8 } } }) },
        &.{ created, chatted, .{ .@"chat.bound" = .{ .chat = strange_chat, .participant = ann, .binding = .{ .human = .{} } } } },

        // Its nodes.
        &.{ created, chatted, added, added },
        &.{ created, chatted, otherwise(.{ .id = root_id }) },
        &.{ created, chatted, otherwise(.{ .parent = null }) },
        &.{ created, chatted, otherwise(.{ .parent = strange_node }) },
        &.{ created, chatted, otherwise(.{ .parent = node_id }) },
        &.{ created, chatted, otherwise(.{ .author = null }) },
        &.{ created, chatted, otherwise(.{ .author = stranger }) },
        &.{ created, chatted, otherwise(.{ .parts = @as([]const model.Part, &.{}) }) },
        &.{ created, chatted, otherwise(.{ .parts = comptime text("", .all) }) },
        &.{ created, chatted, otherwise(.{ .parts = comptime text("\xff", .all) }) },
        &.{ created, chatted, otherwise(.{ .parts = comptime text("For nobody.", .{ .only = &.{} }) }) },
        &.{ created, chatted, otherwise(.{ .parts = comptime text("For whom?", .{ .only = &.{stranger} }) }) },
        &.{ created, chatted, otherwise(.{ .origin = model.Origin{ .copy_of = strange_node } }) },
        &.{ created, chatted, otherwise(.{ .origin = model.Origin{ .edit_of = strange_node } }) },
        &.{ created, chatted, otherwise(.{ .provenance = model.Provenance{ .assembler = 1, .first = strange_node, .input = null } }) },
        &.{ created, chatted, by(.{ .resumes = strange_node }) },
        &.{ created, chatted, by(.{ .resumes = root_id }) },
        // A reply that came to its end, and one of someone else.
        &.{ created, chatted, added, resuming(node_id) },
        &.{ created, chatted, otherwise(.{ .author = ann, .incomplete = true }), resuming(node_id) },
        &.{ created, chatted, by(.{ .carrier = model.Carrier{ .format = "\xff", .model = "" } }) },
        &.{ created, chatted, by(.{ .carrier = model.Carrier{ .format = "", .model = "\xff" } }) },

        // Bo is the author, and the node is the third record.
        &.{ created, chatted, by(.{ .bindings = &[_]model.Bound{.{ .participant = stranger, .seq = 1, .binding = .{ .human = .{} } }} }) },
        &.{ created, chatted, by(.{ .bindings = &[_]model.Bound{.{ .participant = ann, .seq = 4, .binding = .{ .human = .{} } }} }) },
        &.{ created, chatted, by(.{ .bindings = &[_]model.Bound{.{ .participant = bo, .seq = 1, .binding = .{ .human = .{} } }} }) },
        &.{ created, chatted, by(.{ .bindings = &[_]model.Bound{
            .{ .participant = ann, .seq = 1, .binding = .{ .human = .{} } },
            .{ .participant = ann, .seq = 1, .binding = .{ .human = .{} } },
        } }) },
        &.{ peopled(&.{ both[0], both[1], .{ .id = cy, .kind = .character, .name = "Cy" } }), chatted, by(.{
            .bindings = &[_]model.Bound{.{ .participant = cy, .seq = 1, .binding = .{ .character = .{ .budget = scenes.roomy } } }},
        }) },

        // A generated node that its own speaker does not see.
        &.{ created, chatted, otherwise(.{ .parts = comptime text("For Ann.", .{ .only = &.{ann} }), .provenance = made }) },

        // What tells the course of a generation is no record.
        &.{ created, chatted, .{ .@"generation.started" = .{ .generation = .{ .bytes = @splat(1) }, .chat = chat_id, .as = bo } } },
    };

    for (cases, 0..) |bodies, index| {
        errdefer std.debug.print("case {d}\n", .{index});

        try testing.expectError(error.Damaged, restoreBodies(&bench.kernel, bodies));
        try testing.expectEqual(before, bench.kernel.fingerprint());
    }

    // The bodies the cases are made from are sound themselves.
    const generated = comptime by(.{
        .carrier = model.Carrier{ .format = "bytes", .model = "" },
        .bindings = &[_]model.Bound{
            .{ .participant = bo, .seq = 3, .binding = .{ .character = .{ .budget = scenes.roomy } } },
            .{ .participant = ann, .seq = 1, .binding = .{ .human = .{} } },
        },
    });

    try restoreBodies(&bench.kernel, &.{ created, chatted, generated });
    _ = try bench.feed(.{ .dropped = tree_id });
    try restoreBodies(&bench.kernel, &.{ created, chatted, otherwise(.{ .incomplete = true }), resuming(node_id) });
    _ = try bench.feed(.{ .dropped = tree_id });
    try restoreBodies(&bench.kernel, &.{ created, chatWith(&.{.{ .participant = ann, .seq = 2, .binding = .{ .human = .{} } }}), added, moved, bound });
    try testing.expectEqual(1, bench.kernel.trees.count());
}

test "records out of their order or of another tree are refused" {
    var bench: Bench = .init();
    defer bench.deinit();

    const one: Event = .{ .tree = tree_id, .seq = 1, .body = created };
    const two: Event = .{ .tree = tree_id, .seq = 2, .body = chatted };

    var late = one;
    var skipping = two;
    var elsewhere = two;

    late.seq = 2;
    skipping.seq = 3;
    elsewhere.tree = .{ .bytes = @splat(0x11) };

    for ([_][]const Event{ &.{ late, skipping }, &.{ one, skipping }, &.{ one, elsewhere }, &.{ two, one } }) |records| {
        try testing.expectError(error.Damaged, restoreInto(&bench.kernel, tree_id, &.{records}));
    }

    try restoreInto(&bench.kernel, tree_id, &.{&.{ one, two }});
}

test "a tree that brings the ids of an open one is refused" {
    var bench: Bench = .init();
    defer bench.deinit();

    try restoreBodies(&bench.kernel, &.{ created, chatted });

    const before = bench.kernel.fingerprint();
    const twin: TreeId = .{ .bytes = @splat(0x11) };

    const strangers: Body = .{ .@"tree.created" = .{
        .participants = &.{.{ .id = stranger, .kind = .human, .name = "Dee" }},
        .root = root,
    } };

    const elsewhere: Body = .{ .@"chat.created" = .{ .chat = .{ .id = strange_chat, .name = "main", .head = root_id } } };

    // The first shares a chat with the open tree, the second a participant.
    for ([_][2]Body{ .{ strangers, chatted }, .{ created, elsewhere } }) |bodies| {
        try testing.expectError(error.Damaged, restoreInto(&bench.kernel, twin, &.{&.{
            .{ .tree = twin, .seq = 1, .body = bodies[0] },
            .{ .tree = twin, .seq = 2, .body = bodies[1] },
        }}));

        try testing.expectEqual(before, bench.kernel.fingerprint());
    }
}

test "a dropped tree leaves with its generations, and every client hears of their end" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);

    _ = try scene.annSays(&bench, "Hello.");

    const generation = try scene.generate(&bench, scene.bo);

    _ = try bench.report(generation, delta(0, .open, "Good "));

    const dropped = try bench.feed(.{ .dropped = scene.tree });

    try testing.expectEqual(generation, dropped.effects[0].cancel.generation);
    try testing.expectEqual(0, dropped.records.len);

    for ([_]kernel_zig.ConnectionId{ operator, ann_side, cy_side }) |connection| {
        try testing.expectEqual(1, scenes.received(dropped, connection, .@"generation.failed"));
    }

    // Nothing is left that could be found, and a late report finds nothing.
    try testing.expectEqual(0, bench.kernel.trees.count());
    try testing.expectEqual(0, bench.kernel.chats.count());
    try testing.expectEqual(0, bench.kernel.participants.count());
    try testing.expectEqual(0, (try bench.report(generation, .finished)).deliveries.len);

    const read = try bench.refusal(ann_side, .{ .@"chat.read" = .{ .chat = scene.chat, .limit = 1 } });

    try testing.expectEqual(.not_found, read.code);
}

test "a dropped tree that is read again is as it was before its last change" {
    var bench: Bench = .init();
    defer bench.deinit();

    // The records of the tree outlive it in a second bench.
    var source: Bench = .init();
    defer source.deinit();

    const scene = try Scene.set(&bench);
    const twin = try Scene.set(&source);

    try testing.expectEqual(scene.tree, twin.tree);

    for ([_]*Bench{ &bench, &source }) |each| _ = try scene.annSays(each, "Hello.");

    const kept = bench.kernel.fingerprint();

    _ = try scene.annSays(&bench, "This one is lost.");
    _ = try bench.feed(.{ .dropped = scene.tree });

    try restoreInto(&bench.kernel, scene.tree, source.stored.items);
    try testing.expectEqual(kept, bench.kernel.fingerprint());
}

test "a drop touches no other tree" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const generation = try scene.generate(&bench, scene.bo);

    const other = (try bench.reply(operator, .{ .@"tree.create" = .{
        .participants = &.{.{ .kind = .character, .name = "Dee" }},
        .chat = "elsewhere",
    } })).@"tree.create";

    const dropped = try bench.feed(.{ .dropped = other.tree });

    try testing.expectEqual(0, dropped.effects.len);
    try testing.expectEqual(0, dropped.deliveries.len);

    // A tree that is not there is passed over.
    _ = try bench.feed(.{ .dropped = other.tree });
    _ = try bench.report(generation, delta(0, .open, "Good morning."));

    const done = try bench.report(generation, .finished);

    try testing.expectEqual(1, scenes.received(done, operator, .@"node.added"));
}

test "the storage is asked for what the state does not hold, on the word of an operator" {
    var bench: Bench = .init();
    defer bench.deinit();

    const scene = try Scene.set(&bench);
    const unknown: TreeId = .{ .bytes = @splat(0xee) };

    const listed = try bench.send(operator, .{ .@"tree.list" = .{} });

    try testing.expectEqual(.list, listed.answer.?.lookup);

    const absent = try bench.send(operator, .{ .@"tree.open" = .{ .tree = unknown } });

    try testing.expectEqual(unknown, absent.answer.?.lookup.open);

    // An open tree is opened again without effect.
    const before = bench.kernel.fingerprint();

    _ = try bench.reply(operator, .{ .@"tree.open" = .{ .tree = scene.tree } });

    try testing.expectEqual(before, bench.kernel.fingerprint());

    for ([_]protocol.command.Command{ .{ .@"tree.list" = .{} }, .{ .@"tree.open" = .{ .tree = scene.tree } } }) |command| {
        try testing.expectEqual(.forbidden, (try bench.refusal(ann_side, command)).code);
    }
}
