// SPDX-License-Identifier: MPL-2.0

//! The course of a generation: its start, what the runtime layer reports
//! about it, and its end.

const std = @import("std");
const effects = @import("effects");
const protocol = @import("protocol");

const Generation = @import("../state/generation.zig").Generation;
const binding = @import("binding.zig");
const step_zig = @import("../step.zig");
const tree_zig = @import("../state/tree.zig");
const window_zig = @import("../context/window.zig");

const Allocator = std.mem.Allocator;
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
    const located = try speakable(step, role, params.chat, params.as);
    const tree = located.tree;

    // A command that is given twice is told that it was, whatever became
    // of the definitions since.
    try step.expectIdle(located.chat, params.expect);

    if (tree.nodes.count() >= kernel.limits.nodes or tree.size >= kernel.limits.tree_len) return error.Full;

    const budget = try binding.expectBound(step, located.chat, params.as);
    const assembled = try assemble(step, tree, located.chat.head, params.as, budget);
    const id = step.fresh(protocol.id.GenerationId, kernel.generations);

    try step.emit(tree, .@"generation.started", .{
        .generation = id,
        .chat = params.chat,
        .as = params.as,
    });

    // The generation ends where it began: it makes no call, holds no chat,
    // and leaves nothing in the state.
    if (assembled.window.overflows()) {
        try step.emit(tree, .@"generation.failed", .{
            .generation = id,
            .category = .context_overflow,
            .node = null,
            .message = null,
        });

        return .{ .generation = id };
    }

    std.debug.assert(tree_zig.soundCarrier(step.carrier.named));

    const running = try kernel.gpa.create(Generation);
    errdefer kernel.gpa.destroy(running);

    running.* = .{
        .id = id,
        .tree = tree,
        .chat = params.chat,
        .speaker = params.as,
        .carrier = step.carrier.named,
        .first = assembled.first,
        .input = .{ .estimate = assembled.window.total, .reported = null },
    };

    try kernel.generations.ensureUnusedCapacity(kernel.gpa, 1);

    try step.requests.append(step.arena, .{ .generate = .{
        .generation = id,
        .speaker = params.as,
        .reply = budget.reserve,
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
    const located = try speakable(step, role, params.chat, params.as);
    const budget = try binding.expectBound(step, located.chat, params.as);
    const assembled = try assemble(step, located.tree, located.chat.head, params.as, budget);

    return .{
        .first = assembled.first,
        .entered = assembled.turns.len,
        .cut = assembled.window.start,
        .total = assembled.window.total,
        .estimated = assembled.window.estimated,
        .limit = assembled.window.limit,
        .overflows = assembled.window.overflows(),
    };
}

/// Finds the chat in which `as` may speak.
fn speakable(
    step: *Step,
    role: Role,
    chat: protocol.id.ChatId,
    as: ParticipantId,
) error{ InvalidParams, NotFound }!step_zig.Located {
    const located = try step.locate(role, chat);
    const speaker = located.tree.participants.get(as) orelse return error.NotFound;

    // A human writes; only a character is generated.
    if (speaker.kind != .character) return error.InvalidParams;

    return located;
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
        // A provider that says it again says nothing new.
        .input => |tokens| if (running.input.reported == null) {
            running.input.reported = tokens;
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

    // A receiver that does not see the hidden parts counts only the open
    // ones, as it will find them in the node. They are counted before the
    // list makes room, since it may move and leave `parts` behind.
    var open_before: u32 = 0;

    for (parts[0..delta.part]) |part| {
        if (!part.hidden) open_before += 1;
    }

    // The text of a part that opens.
    var first: std.ArrayList(u8) = .empty;
    errdefer first.deinit(gpa);

    if (opens) {
        try running.parts.ensureUnusedCapacity(gpa, 1);
        try first.appendSlice(gpa, delta.text);
    } else {
        try running.parts.items[delta.part].text.ensureUnusedCapacity(gpa, delta.text.len);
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
    const chat = tree.chats.getPtr(running.chat).?;

    const added: ?step_zig.Composed = if (running.size != 0) try step.compose(.{ .tree = tree, .chat = chat }, .{
        .author = running.speaker,
        .parts = try borrow(step.arena, running),
        .incomplete = outcome != .finished,
        .provenance = .{
            .assembler = window_zig.version,
            .resumes = running.resumes,
            .first = running.first,
            .input = running.input,
            .carrier = running.carrier,
            // A chat that generates takes no other binding, so these are
            // the ones the generation began with.
            .bindings = try binding.taken(step.arena, chat, running.speaker),
        },
    }) else null;
    errdefer if (added) |composed| composed.discard();

    const node_id: ?NodeId = if (added) |composed| composed.node.id else null;

    switch (outcome) {
        .finished, .truncated => try step.emit(tree, .@"generation.finished", .{
            .generation = running.id,
            .node = node_id,
            .cut = outcome == .truncated,
        }),
        .canceled => try step.emit(tree, .@"generation.canceled", .{ .generation = running.id, .node = node_id }),
        .failed => |fault| try step.emit(tree, .@"generation.failed", .{
            .generation = running.id,
            .category = fault.category,
            .node = node_id,
            .message = try shown(step.arena, fault.message, kernel.limits.fault_len),
        }),
    }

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

    var len: usize = @min(message.len, limit);

    // A byte that continues a character is not where one ends.
    while (len != 0 and len != message.len and message[len] & 0xc0 == 0x80) len -= 1;

    return if (len == 0) null else try arena.dupe(u8, message[0..len]);
}

/// The parts of a generation as a node holds them. What they point to stays
/// where the generation keeps it, and the node takes its copy. A hidden part
/// is seen by the speaker alone. Every part holds text, because a delta is
/// never empty.
fn borrow(arena: Allocator, running: *const Generation) Allocator.Error![]const model.Part {
    const parts = try arena.alloc(model.Part, running.parts.items.len);

    for (running.parts.items, parts) |part, *borrowed| {
        borrowed.* = .{
            .visibility = if (part.hidden) .{ .only = (&running.speaker)[0..1] } else .all,
            .content = .{ .text = part.text.items },
        };
    }

    return parts;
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
    // The last request of the speaker, and how many nodes the speaker sees
    // from the head down to the node of that request, itself included.
    var last: ?struct { made: model.Provenance, since: usize } = null;
    var at: ?NodeId = head;

    while (at) |id| {
        const node = tree.node(id);

        at = node.parent;

        const author = node.author orelse continue;

        if (last == null and author.eql(speaker) and node.origin == .plain) {
            // A speaker sees every part of a node it generated, and such a
            // node has one, so the node enters `seen` below.
            if (node.provenance) |made| last = .{ .made = made, .since = seen.len + 1 };
        }

        const projected = try tree_zig.project(step.arena, node, .{ .participant = speaker });

        if (projected.parts.len != 0) {
            const turn: effects.Request.Turn = .{
                .node = id,
                .author = author,
                .name = tree.participants.get(author).?.name,
                .incomplete = node.incomplete,
                .resumes = if (projected.provenance) |made| made.resumes else null,
                .parts = projected.parts,
            };

            try seen.append(step.arena, .{ .node = id, .turn = turn, .cost = step.carrier.measure.turn(speaker, turn) });
        }

        // A request that held no node recorded none, and the walk then
        // goes to the root as it does without a request.
        const first = (last orelse continue).made.first orelse continue;

        if (first.eql(id)) break;
    }

    std.mem.reverse(NodeId, seen.items(.node));
    std.mem.reverse(effects.Request.Turn, seen.items(.turn));
    std.mem.reverse(effects.format.Cost, seen.items(.cost));

    // What the provider took for that request is everything before its
    // node, counted by the provider itself. Another format or another model
    // takes something else for the same text.
    const earlier: ?window_zig.Earlier = earlier: {
        const request = last orelse break :earlier null;
        const carrier = request.made.carrier orelse break :earlier null;
        const input = request.made.input orelse break :earlier null;

        if (!carrier.eql(step.carrier.named)) break :earlier null;

        break :earlier .{ .at = seen.len - request.since, .reported = input.reported orelse break :earlier null };
    };

    const window = window_zig.assemble(seen.items(.cost), earlier, budget, step.kernel.limits.margin, step.carrier.measure.added(.{}));

    return .{
        .turns = seen.items(.turn)[window.start..],
        .first = if (window.start < seen.len) seen.items(.node)[window.start] else null,
        .window = window,
    };
}
