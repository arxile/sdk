// SPDX-License-Identifier: MPL-2.0

//! The course of a generation: its start, what the runtime layer reports
//! about it, and its end.

const std = @import("std");
const protocol = @import("protocol");
const effects = @import("effects");

const step_zig = @import("../step.zig");
const tree_zig = @import("../state/tree.zig");
const Generation = @import("../state/generation.zig").Generation;

const Allocator = std.mem.Allocator;
const Category = protocol.event.Body.GenerationFailed.Category;
const Command = protocol.command.Command;
const HandleError = step_zig.HandleError;
const NodeId = protocol.id.NodeId;
const ParticipantId = protocol.id.ParticipantId;
const Reply = protocol.command.Reply;
const Role = protocol.model.Role;
const Step = step_zig.Step;
const Tree = tree_zig.Tree;
const model = protocol.model;

const Outcome = union(enum) {
    finished,
    canceled,
    failed: Category,
};

pub fn start(step: *Step, role: Role, params: Command.GenerationStart) HandleError!Reply.GenerationStart {
    try step_zig.requireOperator(role);

    const kernel = step.kernel;
    const located = try step.locate(role, params.chat);
    const tree = located.tree;
    const speaker = tree.participant(params.as) orelse return error.NotFound;

    // A human writes; only a character is generated.
    if (speaker.kind != .character) return error.InvalidParams;

    try step.expectIdle(located.chat, params.expect);

    if (tree.nodes.count() >= kernel.limits.nodes or tree.size >= kernel.limits.tree_len) return error.Full;

    const running = try kernel.gpa.create(Generation);
    errdefer kernel.gpa.destroy(running);

    running.* = .{
        .id = step.fresh(protocol.id.GenerationId, kernel.generations),
        .tree = tree,
        .chat = params.chat,
        .speaker = params.as,
    };

    try kernel.generations.ensureUnusedCapacity(kernel.gpa, 1);

    try step.emit(tree, .{ .@"generation.started" = .{
        .generation = running.id,
        .chat = params.chat,
        .as = params.as,
    } }, .transient);

    try step.requests.append(step.arena, .{ .generate = .{
        .generation = running.id,
        .speaker = params.as,
        .transcript = try transcript(step.arena, tree, located.chat.chat.head, params.as),
    } });

    kernel.generations.putAssumeCapacityNoClobber(running.id, running);
    located.chat.state = .{ .generating = running.id };
    step.commit(tree);

    return .{ .generation = running.id };
}

pub fn cancel(step: *Step, role: Role, params: Command.GenerationCancel) HandleError!Reply.Empty {
    try step_zig.requireOperator(role);

    const running = step.kernel.generations.get(params.generation) orelse return error.NotFound;

    try step.requests.append(step.arena, .{ .cancel = .{ .generation = running.id } });
    try finish(step, running, .canceled);

    return .{};
}

/// Takes what the runtime layer reports. A report about a generation that
/// has ended is late and is dropped.
pub fn report(step: *Step, result: effects.Result) Allocator.Error!void {
    const running = step.kernel.generations.get(result.generation) orelse return;

    switch (result.item) {
        .delta => |delta| try receive(step, running, delta),
        .finished => try finish(step, running, .finished),
        .failed => |category| try finish(step, running, .{ .failed = category }),
    }
}

fn receive(step: *Step, running: *Generation, delta: effects.Item.Delta) Allocator.Error!void {
    const gpa = step.kernel.gpa;
    const limits = step.kernel.limits;
    const parts = running.parts.items;

    // The parts arrive in order, a part does not change whether it is
    // hidden, and a delta carries text within the bound. Anything else is
    // an answer the kernel cannot take, and the generation ends on it.
    const continues = parts.len != 0 and delta.part == parts.len - 1 and delta.hidden == parts[parts.len - 1].hidden;
    const opens = delta.part == parts.len and parts.len < limits.parts;

    const acceptable = (continues or opens) and
        delta.text.len != 0 and
        delta.text.len <= limits.generated_len - running.size and
        std.unicode.utf8ValidateSlice(delta.text);

    if (!acceptable) {
        try step.requests.append(step.arena, .{ .cancel = .{ .generation = running.id } });

        return finish(step, running, .{ .failed = .invalid_response });
    }

    if (opens) {
        try running.parts.ensureUnusedCapacity(gpa, 1);
    } else {
        try running.parts.items[delta.part].text.ensureUnusedCapacity(gpa, delta.text.len);
    }

    var first: std.ArrayList(u8) = .empty;
    errdefer first.deinit(gpa);

    if (opens) try first.appendSlice(gpa, delta.text);

    // A receiver that does not see the hidden parts counts only the open
    // ones, as it will find them in the node.
    var open_before: u32 = 0;

    for (parts[0..delta.part]) |part| {
        if (!part.hidden) open_before += 1;
    }

    step.delta = .{ .speaker = running.speaker, .open_index = open_before };
    defer step.delta = null;

    try step.emit(running.tree, .{ .@"generation.delta" = .{
        .generation = running.id,
        .part = delta.part,
        .visibility = try visibility(step.arena, delta.hidden, running.speaker),
        .text = delta.text,
    } }, .transient);

    if (opens) {
        running.parts.appendAssumeCapacity(.{ .hidden = delta.hidden, .text = first });
    } else {
        running.parts.items[delta.part].text.appendSliceAssumeCapacity(delta.text);
    }

    running.size += delta.text.len;
    step.commit(running.tree);
}

/// Ends a generation. It adds a node when text arrived, and marks the node
/// incomplete unless the generation finished.
fn finish(step: *Step, running: *Generation, outcome: Outcome) Allocator.Error!void {
    const kernel = step.kernel;
    const tree = running.tree;
    const chat = tree.chat(running.chat).?;
    const owned = tree.arena.allocator();

    const added: ?model.Node = if (running.size != 0) .{
        .id = step.fresh(NodeId, tree.nodes),
        .parent = chat.chat.head,
        .author = running.speaker,
        .parts = try collect(owned, running),
        .created = step.now,
        .origin = .plain,
        .incomplete = outcome != .finished,
    } else null;

    const node_id: ?NodeId = if (added) |node| node.id else null;

    if (added) |node| {
        try tree.nodes.ensureUnusedCapacity(tree.gpa, 1);
        try step.emit(tree, .{ .@"node.added" = .{ .node = node } }, .durable);
        try step.emit(tree, .{ .@"chat.moved" = .{ .chat = running.chat, .head = node.id } }, .durable);
    }

    try step.emit(tree, switch (outcome) {
        .finished => .{ .@"generation.finished" = .{ .generation = running.id, .node = node_id } },
        .canceled => .{ .@"generation.canceled" = .{ .generation = running.id, .node = node_id } },
        .failed => |category| .{ .@"generation.failed" = .{
            .generation = running.id,
            .category = category,
            .node = node_id,
        } },
    }, .transient);

    if (added) |node| {
        tree.nodes.putAssumeCapacityNoClobber(node.id, node);
        tree.size += running.size;
        chat.chat.head = node.id;
    }

    chat.state = .idle;
    _ = kernel.generations.orderedRemove(running.id);
    step.commit(tree);
    running.destroy(kernel.gpa);
}

/// The parts of the node that a generation adds, owned by the tree. Every
/// part holds text, because a delta is never empty.
fn collect(owned: Allocator, running: *const Generation) Allocator.Error![]const model.Part {
    const parts = try owned.alloc(model.Part, running.parts.items.len);

    for (running.parts.items, parts) |part, *collected| {
        collected.* = .{
            .visibility = try visibility(owned, part.hidden, running.speaker),
            .content = .{ .text = try owned.dupe(u8, part.text.items) },
        };
    }

    return parts;
}

/// A hidden part is seen by the speaker alone.
fn visibility(allocator: Allocator, hidden: bool, speaker: ParticipantId) Allocator.Error!model.Visibility {
    if (!hidden) return .all;

    return .{ .only = try allocator.dupe(ParticipantId, &.{speaker}) };
}

/// The path from the root to `head` as the speaker sees it. The root and
/// the nodes of which the speaker sees nothing are left out.
fn transcript(
    arena: Allocator,
    tree: *const Tree,
    head: NodeId,
    speaker: ParticipantId,
) Allocator.Error![]const effects.Request.Turn {
    var turns: std.ArrayList(effects.Request.Turn) = .empty;
    var at: ?NodeId = head;

    while (at) |id| {
        const node = tree.node(id);

        at = node.parent;

        const author = node.author orelse continue;
        const seen = try tree_zig.project(arena, node, .{ .participant = speaker });

        if (seen.parts.len == 0) continue;

        try turns.append(arena, .{
            .author = author,
            .name = tree.participant(author).?.name,
            .parts = seen.parts,
        });
    }

    std.mem.reverse(effects.Request.Turn, turns.items);

    return turns.items;
}
