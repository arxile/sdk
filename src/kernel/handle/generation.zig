// SPDX-License-Identifier: MPL-2.0

//! The course of a generation: its start, what the runtime layer reports
//! about it, and its end.

const std = @import("std");
const protocol = @import("protocol");
const effects = @import("effects");

const step_zig = @import("../step.zig");
const tree_zig = @import("../state/tree.zig");
const window_zig = @import("../context/window.zig");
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
    /// The provider cut the reply at its limit.
    truncated,
    canceled,
    failed: effects.Item.Fault,
};

pub fn start(step: *Step, role: Role, params: Command.GenerationStart) HandleError!Reply.GenerationStart {
    const kernel = step.kernel;
    const located = try step.locate(role, params.chat);
    const tree = located.tree;
    const speaker = tree.participant(params.as) orelse return error.NotFound;

    // A human writes; only a character is generated.
    if (speaker.kind != .character) return error.InvalidParams;

    if (!window_zig.valid(params.budget)) return error.InvalidParams;

    try step.expectIdle(located.chat, params.expect);

    if (tree.nodes.count() >= kernel.limits.nodes or tree.size >= kernel.limits.tree_len) return error.Full;

    const assembled = try assemble(step, tree, located.chat.chat.head, params.as, params.budget);
    const id = step.fresh(protocol.id.GenerationId, kernel.generations);

    try step.emit(tree, .{ .@"generation.started" = .{
        .generation = id,
        .chat = params.chat,
        .as = params.as,
    } }, .transient);

    // The generation ends where it began: it makes no call, holds no chat,
    // and leaves nothing in the state.
    if (assembled.window.overflows) {
        try step.emit(tree, .{ .@"generation.failed" = .{
            .generation = id,
            .category = .context_overflow,
            .node = null,
            .message = null,
        } }, .transient);

        return .{ .generation = id };
    }

    const running = try kernel.gpa.create(Generation);
    errdefer kernel.gpa.destroy(running);

    running.* = .{
        .id = id,
        .tree = tree,
        .chat = params.chat,
        .speaker = params.as,
        .provenance = .{
            .assembler = window_zig.version,
            .first = assembled.first,
            .input = .{ .estimate = assembled.window.total, .reported = null },
        },
    };

    try kernel.generations.ensureUnusedCapacity(kernel.gpa, 1);

    try step.requests.append(step.arena, .{ .generate = .{
        .generation = id,
        .speaker = params.as,
        .reply = params.budget.reserve,
        .transcript = assembled.turns,
    } });

    kernel.generations.putAssumeCapacityNoClobber(id, running);
    located.chat.state = .{ .generating = id };
    step.commit(tree);

    return .{ .generation = id };
}

/// Answers with the window that `start` would send at the head. It is a
/// read, so a chat that is generating and a tree that is full answer too.
pub fn preview(step: *Step, role: Role, params: Command.GenerationPreview) HandleError!Reply.GenerationPreview {
    const located = try step.locate(role, params.chat);
    const speaker = located.tree.participant(params.as) orelse return error.NotFound;

    if (speaker.kind != .character) return error.InvalidParams;

    if (!window_zig.valid(params.budget)) return error.InvalidParams;

    const assembled = try assemble(step, located.tree, located.chat.chat.head, params.as, params.budget);

    return .{
        .first = assembled.first,
        .entered = assembled.turns.len,
        .cut = assembled.window.start,
        .total = assembled.window.total,
        .estimated = assembled.window.estimated,
        .limit = assembled.window.limit,
        .overflows = assembled.window.overflows,
    };
}

pub fn cancel(step: *Step, params: Command.GenerationCancel) HandleError!Reply.Empty {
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
        .input => |tokens| {
            const input = &running.provenance.input.?;

            // A provider that says it again says nothing new.
            if (input.reported == null) input.reported = tokens;
        },
        .finished => try finish(step, running, .finished),
        .truncated => try finish(step, running, .truncated),
        .failed => |fault| try finish(step, running, .{ .failed = fault }),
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

    try step.emitDelta(running.tree, .{
        .generation = running.id,
        .speaker = running.speaker,
        .part = delta.part,
        .open = if (delta.hidden) null else open_before,
        .text = delta.text,
    });

    if (opens) {
        running.parts.appendAssumeCapacity(.{ .hidden = delta.hidden, .text = first });
    } else {
        running.parts.items[delta.part].text.appendSliceAssumeCapacity(delta.text);
    }

    running.size += delta.text.len;
    step.commit(running.tree);
}

/// Ends a generation. It adds a node when text arrived, and marks the node
/// incomplete unless the reply came to its own end. A reply that the
/// provider cut finished all the same: nothing failed, and its author may
/// continue it. The event says that it was cut, since a reply cut before
/// any text arrived leaves no node to say so.
fn finish(step: *Step, running: *Generation, outcome: Outcome) Allocator.Error!void {
    const kernel = step.kernel;
    const tree = running.tree;
    const chat = tree.chat(running.chat).?;

    const added: ?step_zig.Composed = if (running.size != 0) try step.compose(.{ .tree = tree, .chat = chat }, .{
        .author = running.speaker,
        .parts = try borrow(step.arena, running),
        .incomplete = outcome != .finished,
        .provenance = running.provenance,
    }) else null;
    errdefer if (added) |composed| composed.discard();

    const node_id: ?NodeId = if (added) |composed| composed.node.id else null;

    try step.emit(tree, switch (outcome) {
        .finished, .truncated => .{ .@"generation.finished" = .{
            .generation = running.id,
            .node = node_id,
            .cut = outcome == .truncated,
        } },
        .canceled => .{ .@"generation.canceled" = .{ .generation = running.id, .node = node_id } },
        .failed => |fault| .{ .@"generation.failed" = .{
            .generation = running.id,
            .category = fault.category,
            .node = node_id,
            .message = try shown(step.arena, fault.message, kernel.limits.fault_len),
        } },
    }, .transient);

    if (added) |composed| composed.attach();

    chat.state = .idle;
    _ = kernel.generations.orderedRemove(running.id);
    step.commit(tree);
    running.destroy(kernel.gpa);
}

/// What a provider said of a fault as a client is shown it: null for
/// nothing and for bytes that are no text, and cut where a character ends
/// at `limit` bytes or before. The words come from outside and are passed
/// on unread. The result lives in `arena`.
fn shown(arena: Allocator, message: []const u8, limit: usize) Allocator.Error!?[]const u8 {
    if (!std.unicode.utf8ValidateSlice(message)) return null;

    var len = @min(message.len, limit);

    // A byte that continues a character is not where one ends.
    while (len != 0 and len != message.len and message[len] & 0xc0 == 0x80) len -= 1;

    return if (len == 0) null else try arena.dupe(u8, message[0..len]);
}

/// The parts of a generation as a node holds them. The texts stay where
/// the generation keeps them, and the node takes its copy. Every part
/// holds text, because a delta is never empty.
fn borrow(arena: Allocator, running: *const Generation) Allocator.Error![]const model.Part {
    const parts = try arena.alloc(model.Part, running.parts.items.len);

    for (running.parts.items, parts) |part, *borrowed| {
        borrowed.* = .{
            .visibility = try visibility(arena, part.hidden, running.speaker),
            .content = .{ .text = part.text.items },
        };
    }

    return parts;
}

/// A hidden part is seen by the speaker alone.
fn visibility(allocator: Allocator, hidden: bool, speaker: ParticipantId) Allocator.Error!model.Visibility {
    if (!hidden) return .all;

    return .{ .only = try allocator.dupe(ParticipantId, &.{speaker}) };
}

/// A node of the path that the speaker sees.
const Seen = struct {
    node: NodeId,
    turn: effects.Request.Turn,
    cost: effects.format.Cost,
};

const Assembled = struct {
    /// What enters the request, up to the head. It lives in the arena of
    /// the step.
    turns: []const effects.Request.Turn,
    /// The node of the first turn; null when no turn enters.
    first: ?NodeId,
    window: window_zig.Window,
};

/// The history of a request by `speaker` at `head`. The walk goes back to
/// where the last request of the speaker on this path began, so a request
/// continues the one before it; the root and the nodes of which the speaker
/// sees nothing are left out.
fn assemble(
    step: *Step,
    tree: *const Tree,
    head: NodeId,
    speaker: ParticipantId,
    budget: model.Budget,
) Allocator.Error!Assembled {
    var seen: std.MultiArrayList(Seen) = .empty;
    var began: ?model.Provenance = null;
    // How many nodes the speaker sees from the head down to the node of
    // that request, itself included.
    var since: usize = 0;
    var at: ?NodeId = head;

    while (at) |id| {
        const node = tree.node(id);

        at = node.parent;

        const author = node.author orelse continue;

        if (began == null and author.eql(speaker) and node.origin == .plain) {
            began = node.provenance;

            // A speaker sees every part of a node it generated, and such a
            // node has one, so the node enters `seen` below.
            if (began != null) since = seen.len + 1;
        }

        const projected = try tree_zig.project(step.arena, node, .{ .participant = speaker });

        if (projected.parts.len != 0) {
            const turn: effects.Request.Turn = .{
                .author = author,
                .name = tree.participant(author).?.name,
                .incomplete = node.incomplete,
                .parts = projected.parts,
            };

            try seen.append(step.arena, .{ .node = id, .turn = turn, .cost = step.kernel.measure.turn(speaker, turn) });
        }

        // A request that held no node recorded none, and the walk then
        // goes to the root as it does without a request.
        const first = (began orelse continue).first orelse continue;

        if (first.eql(id)) break;
    }

    std.mem.reverse(NodeId, seen.items(.node));
    std.mem.reverse(effects.Request.Turn, seen.items(.turn));
    std.mem.reverse(effects.format.Cost, seen.items(.cost));

    // What the provider took for that request is everything before its
    // node, counted by the provider itself.
    const earlier: ?window_zig.Earlier = earlier: {
        const input = (began orelse break :earlier null).input orelse break :earlier null;

        break :earlier .{ .at = seen.len - since, .reported = input.reported orelse break :earlier null };
    };

    const kernel = step.kernel;
    const window = window_zig.assemble(seen.items(.cost), earlier, budget, kernel.limits.margin, kernel.measure.added);

    return .{
        .turns = seen.items(.turn)[window.start..],
        .first = if (window.start < seen.len) seen.items(.node)[window.start] else null,
        .window = window,
    };
}
