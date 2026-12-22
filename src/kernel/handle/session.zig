// SPDX-License-Identifier: MPL-2.0

//! The commands that open a connection and that read and change trees,
//! chats, and nodes.

const std = @import("std");
const protocol = @import("protocol");

const kernel_zig = @import("../kernel.zig");
const step_zig = @import("../step.zig");
const tree_zig = @import("../state/tree.zig");

const Allocator = std.mem.Allocator;
const Command = protocol.command.Command;
const HandleError = step_zig.HandleError;
const Limits = kernel_zig.Limits;
const NodeId = protocol.id.NodeId;
const ParticipantId = protocol.id.ParticipantId;
const Reply = protocol.command.Reply;
const Role = protocol.model.Role;
const Step = step_zig.Step;
const Tree = tree_zig.Tree;
const model = protocol.model;

pub fn hello(step: *Step, connection: *kernel_zig.Connection, params: Command.Hello) HandleError!Reply.Hello {
    _ = step;

    if (std.mem.findScalar(u32, params.versions, protocol.version) == null) return error.InvalidParams;

    connection.stage = .ready;

    return .{ .version = protocol.version, .role = connection.role };
}

pub fn treeCreate(step: *Step, params: Command.TreeCreate) HandleError!Reply.TreeCreate {
    const kernel = step.kernel;
    const limits = kernel.limits;

    if (params.participants.len == 0 or params.participants.len > limits.participants) return error.InvalidParams;
    if (!validName(limits, params.chat)) return error.InvalidParams;

    for (params.participants) |new| {
        if (!validName(limits, new.name)) return error.InvalidParams;
    }

    const tree = try Tree.create(kernel.gpa, step.fresh(protocol.id.TreeId, kernel.trees), step.ids.next(NodeId));
    errdefer tree.destroy();

    const owned = tree.arena.allocator();

    try tree.participants.ensureTotalCapacity(tree.gpa, params.participants.len);

    const created = try step.arena.alloc(ParticipantId, params.participants.len);

    for (params.participants, created) |new, *id| {
        id.* = step.fresh(ParticipantId, kernel.participants);

        tree.participants.appendAssumeCapacity(.{
            .id = id.*,
            .kind = new.kind,
            .name = try owned.dupe(u8, new.name),
        });
    }

    const root: model.Node = .{
        .id = tree.root,
        .parent = null,
        .author = null,
        .parts = &.{},
        .created = step.now,
        .origin = .plain,
        .incomplete = false,
    };

    const chat: model.Chat = .{
        .id = step.fresh(protocol.id.ChatId, kernel.chats),
        .name = try owned.dupe(u8, params.chat),
        .head = tree.root,
    };

    try tree.nodes.put(tree.gpa, tree.root, root);
    try tree.chats.append(tree.gpa, .{ .chat = chat });
    try kernel.trees.ensureUnusedCapacity(kernel.gpa, 1);
    try kernel.chats.ensureUnusedCapacity(kernel.gpa, 1);
    try kernel.participants.ensureUnusedCapacity(kernel.gpa, created.len);
    try step.emit(tree, .@"tree.created", .{ .participants = tree.participants.items, .root = root });
    try step.emit(tree, .@"chat.created", .{ .chat = chat });

    kernel.trees.putAssumeCapacityNoClobber(tree.id, tree);
    kernel.chats.putAssumeCapacityNoClobber(chat.id, tree);

    for (created) |id| kernel.participants.putAssumeCapacityNoClobber(id, tree);

    step.commit(tree);

    return .{ .tree = tree.id, .root = tree.root, .chat = chat.id, .participants = created };
}

/// Takes a tree out of the state, with the generations that run in it. A
/// tree that is not there is passed over.
pub fn drop(step: *Step, id: protocol.id.TreeId) Allocator.Error!void {
    const kernel = step.kernel;
    const tree = kernel.trees.get(id) orelse return;

    for (kernel.generations.values()) |running| {
        if (running.tree != tree) continue;

        try step.requests.append(step.arena, .{ .cancel = .{ .generation = running.id } });
        try step.emit(tree, .@"generation.failed", .{
            .generation = running.id,
            .category = .internal,
            .node = null,
            .message = null,
        });
    }

    // From the last to the first, so that a removal moves none that is
    // still to be looked at.
    var at = kernel.generations.count();

    while (at != 0) {
        at -= 1;

        const running = kernel.generations.values()[at];

        if (running.tree != tree) continue;

        kernel.generations.orderedRemoveAt(at);
        running.destroy(kernel.gpa);
    }

    for (tree.chats.items) |chat| _ = kernel.chats.orderedRemove(chat.chat.id);
    for (tree.participants.items) |participant| _ = kernel.participants.orderedRemove(participant.id);

    _ = kernel.trees.orderedRemove(id);
    tree.destroy();
}

pub fn treeRead(step: *Step, role: Role, params: Command.TreeRead) HandleError!Reply.TreeRead {
    const tree = try step.find(role, params.tree);

    const chats = try step.arena.alloc(model.Chat, tree.chats.items.len);

    for (tree.chats.items, chats) |source, *chat| chat.* = source.chat;

    return .{ .participants = tree.participants.items, .chats = chats };
}

pub fn chatRead(step: *Step, role: Role, params: Command.ChatRead) HandleError!Reply.ChatRead {
    const located = try step.locate(role, params.chat);

    // A read asks for at most so many nodes; fewer is still an answer.
    const limit: usize = @min(params.limit, step.kernel.limits.read);

    var nodes: std.ArrayList(model.Node) = .empty;
    var at: ?NodeId = located.chat.chat.head;

    while (at) |id| : (at = located.tree.node(id).parent) {
        if (nodes.items.len == limit) break;

        try nodes.append(step.arena, try tree_zig.project(step.arena, located.tree.node(id), role));
    }

    return .{ .nodes = nodes.items };
}

pub fn chatMove(step: *Step, role: Role, params: Command.ChatMove) HandleError!Reply.Empty {
    const located = try step.locate(role, params.chat);

    if (!located.tree.nodes.contains(params.to)) return error.NotFound;

    try step.expectIdle(located.chat, params.expect);

    // A move to the head changes nothing and tells nothing.
    if (located.chat.chat.head.eql(params.to)) return .{};

    try step.emit(located.tree, .@"chat.moved", .{ .chat = params.chat, .head = params.to });

    located.chat.chat.head = params.to;
    step.commit(located.tree);

    return .{};
}

pub fn nodeAppend(step: *Step, role: Role, params: Command.NodeAppend) HandleError!Reply.NodeAppend {
    const located = try step.locate(role, params.chat);
    const tree = located.tree;
    const limits = step.kernel.limits;

    switch (role) {
        .operator => {},
        // A participant writes as itself only.
        .participant => |self| if (!self.eql(params.author)) return error.Forbidden,
    }

    if (tree.participant(params.author) == null) return error.NotFound;

    const size = measure(limits, tree, params.parts) orelse return error.InvalidParams;

    try step.expectIdle(located.chat, params.expect);

    if (tree.nodes.count() >= limits.nodes or size > limits.tree_len -| tree.size) return error.Full;

    const composed = try step.compose(located, .{
        .author = params.author,
        .parts = params.parts,
        .incomplete = false,
    });

    composed.attach();
    step.commit(tree);

    return .{ .node = composed.node.id };
}

pub fn validName(limits: Limits, name: []const u8) bool {
    return name.len != 0 and name.len <= limits.name_len and std.unicode.utf8ValidateSlice(name);
}

/// The bytes of text in `parts`, or null when the parts are not what a
/// node may hold.
fn measure(limits: Limits, tree: *const Tree, parts: []const model.Part) ?usize {
    if (parts.len == 0 or parts.len > limits.parts) return null;

    var size: usize = 0;

    for (parts) |part| {
        switch (part.content) {
            .text => |text| {
                // An empty part says nothing and cannot be told from a mistake.
                if (text.len == 0 or text.len > limits.text_len) return null;
                if (!std.unicode.utf8ValidateSlice(text)) return null;

                size += text.len;
            },
        }

        switch (part.visibility) {
            .all => {},
            // A part that nobody may see is a mistake as well.
            .only => |allowed| {
                if (allowed.len == 0 or allowed.len > limits.participants) return null;

                for (allowed) |id| {
                    if (tree.participant(id) == null) return null;
                }
            },
        }
    }

    return size;
}
