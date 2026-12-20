// SPDX-License-Identifier: MPL-2.0

//! One step of the kernel: what a handler needs to check a command, to
//! compose events, and to commit.
//!
//! A handler does everything that can fail first, composing its events
//! along the way, and changes the state last, with operations that cannot
//! fail. A step that fails therefore leaves the state as it was.

const std = @import("std");
const protocol = @import("protocol");
const effects = @import("effects");

const generation = @import("handle/generation.zig");
const ids = @import("ids.zig");
const kernel_zig = @import("kernel.zig");
const session = @import("handle/session.zig");
const tree_zig = @import("state/tree.zig");

const Allocator = std.mem.Allocator;
const Answer = kernel_zig.Answer;
const Body = protocol.event.Body;
const Command = protocol.command.Command;
const ConnectionId = kernel_zig.ConnectionId;
const Kernel = kernel_zig.Kernel;
const Reply = protocol.command.Reply;
const Role = protocol.model.Role;
const Tree = tree_zig.Tree;

/// Why a command is refused. Each becomes a code of the protocol.
pub const Refusal = error{ Forbidden, NotFound, Conflict, Busy, Full, InvalidParams };

pub const HandleError = Refusal || Allocator.Error;

pub const Durability = enum {
    /// Changes the tree: it is numbered, stored, and sent.
    durable,
    /// Tells the course of something whose result other events record: it
    /// is sent only, under the number of the last change.
    transient,
};

pub const Located = struct {
    tree: *Tree,
    chat: *Tree.Chat,
};

/// What a node is made of. The parts are borrowed, and the node takes a
/// copy of them.
pub const Draft = struct {
    author: protocol.id.ParticipantId,
    parts: []const protocol.model.Part,
    incomplete: bool,
};

/// A node composed at the head of a chat, with the events that tell of
/// it, and not yet part of its tree. A step either attaches it or, when it
/// fails after composing, discards it.
pub const Composed = struct {
    located: Located,
    node: protocol.model.Node,
    /// The bytes of text in the node.
    size: usize,
    /// The one allocation that holds what the node points to.
    block: []u8,

    /// Makes the node part of its tree and moves the head to it. It
    /// cannot fail, since `compose` reserved the room.
    pub fn attach(composed: Composed) void {
        const tree = composed.located.tree;

        tree.nodes.putAssumeCapacityNoClobber(composed.node.id, composed.node);
        tree.size += composed.size;
        composed.located.chat.chat.head = composed.node.id;
    }

    /// Gives the node back, so that the arena of the tree holds nothing
    /// of a node that never joined it.
    pub fn discard(composed: Composed) void {
        composed.located.tree.arena.allocator().free(composed.block);
    }
};

/// How a delta is numbered for a receiver that does not see the hidden
/// parts of the speaker.
pub const DeltaView = struct {
    speaker: protocol.id.ParticipantId,
    /// The index of the part among the open parts.
    open_index: u32,
};

pub const Step = struct {
    kernel: *Kernel,
    arena: Allocator,
    ids: ids.Source,
    now: i64,
    answer: ?Answer = null,
    /// The head that a `Conflict` reports.
    conflict_head: ?protocol.id.NodeId = null,
    /// Set while a delta is emitted.
    delta: ?DeltaView = null,
    /// The changes composed for the tree this step touches. The tree
    /// counts them at `commit`.
    emitted: u64 = 0,
    deliveries: std.ArrayList(kernel_zig.Delivery) = .empty,
    records: std.ArrayList(protocol.event.Event) = .empty,
    requests: std.ArrayList(effects.Request) = .empty,

    pub fn init(kernel: *Kernel, arena: Allocator, now: i64, entropy: [ids.entropy_len]u8) Step {
        return .{ .kernel = kernel, .arena = arena, .ids = .init(now, entropy), .now = now };
    }

    pub fn output(step: *const Step) kernel_zig.Output {
        return .{
            .answer = step.answer,
            .deliveries = step.deliveries.items,
            .records = step.records.items,
            .effects = step.requests.items,
        };
    }

    pub fn run(step: *Step, connection: ConnectionId, command: Command) Allocator.Error!Answer {
        const reply = step.dispatch(connection, command) catch |err| {
            const code: protocol.failure.Code = switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Forbidden => .forbidden,
                error.NotFound => .not_found,
                error.Conflict => .conflict,
                error.Busy => .busy,
                error.Full => .full,
                error.InvalidParams => .invalid_params,
            };

            return .{ .refused = .{ .code = code, .head = if (code == .conflict) step.conflict_head else null } };
        };

        return .{ .reply = reply };
    }

    fn dispatch(step: *Step, connection: ConnectionId, command: Command) HandleError!Reply {
        const state = step.kernel.connections.getPtr(connection) orelse return error.Forbidden;
        const role = state.role;

        // A connection settles the version before anything else, and once.
        if ((state.stage == .greeting) != (command == .hello)) return error.Forbidden;

        return switch (command) {
            .hello => |params| .{ .hello = try session.hello(step, state, params) },
            .@"tree.create" => |params| .{ .@"tree.create" = try session.treeCreate(step, role, params) },
            .@"tree.read" => |params| .{ .@"tree.read" = try session.treeRead(step, role, params) },
            .@"chat.read" => |params| .{ .@"chat.read" = try session.chatRead(step, role, params) },
            .@"chat.move" => |params| .{ .@"chat.move" = try session.chatMove(step, role, params) },
            .@"node.append" => |params| .{ .@"node.append" = try session.nodeAppend(step, role, params) },
            .@"generation.start" => |params| .{ .@"generation.start" = try generation.start(step, role, params) },
            .@"generation.cancel" => |params| .{ .@"generation.cancel" = try generation.cancel(step, role, params) },
        };
    }

    /// An id that `taken` does not hold yet. The runtime layer may repeat
    /// a time and an entropy, and then the source repeats its ids; passing
    /// over the ones in use keeps a new thing from replacing an old one.
    pub fn fresh(step: *Step, comptime Id: type, taken: anytype) Id {
        while (true) {
            const id = step.ids.next(Id);

            if (!taken.contains(id)) return id;
        }
    }

    /// Finds a chat for `role`. A tree that does not admit the role looks
    /// as if it did not exist.
    pub fn locate(step: *Step, role: Role, id: protocol.id.ChatId) Refusal!Located {
        const tree = step.kernel.chats.get(id) orelse return error.NotFound;

        if (!tree.admits(role)) return error.NotFound;

        return .{ .tree = tree, .chat = tree.chat(id).? };
    }

    /// Refuses a change of a chat that is generating, or whose head is not
    /// the one the client expects.
    pub fn expectIdle(step: *Step, chat: *const Tree.Chat, expect: protocol.id.NodeId) Refusal!void {
        if (chat.state != .idle) return error.Busy;

        if (!chat.chat.head.eql(expect)) {
            step.conflict_head = chat.chat.head;

            return error.Conflict;
        }
    }

    /// Composes a node at the head of a chat: its copy of the parts, room
    /// for it among the nodes, and the events that tell of it and of the
    /// head moving to it. The tree changes only when the node is attached.
    pub fn compose(step: *Step, located: Located, draft: Draft) Allocator.Error!Composed {
        const tree = located.tree;
        const owned = tree.arena.allocator();

        try tree.nodes.ensureUnusedCapacity(tree.gpa, 1);

        // Nothing else is taken from the arena of the tree until the node
        // is attached, so the copy stays the allocation made last and can
        // be given back.
        const copy = try tree_zig.copyParts(owned, draft.parts);
        errdefer owned.free(copy.block);

        const node: protocol.model.Node = .{
            .id = step.fresh(protocol.id.NodeId, tree.nodes),
            .parent = located.chat.chat.head,
            .author = draft.author,
            .parts = copy.parts,
            .created = step.now,
            .origin = .plain,
            .incomplete = draft.incomplete,
        };

        try step.emit(tree, .{ .@"node.added" = .{ .node = node } }, .durable);
        try step.emit(tree, .{ .@"chat.moved" = .{ .chat = located.chat.chat.id, .head = node.id } }, .durable);

        return .{ .located = located, .node = node, .size = copy.size, .block = copy.block };
    }

    /// Composes an event of `tree` for every connection that may see it.
    /// Only a durable event takes a number, and every admitted connection
    /// receives every durable event, so that a receiver sees no gap where
    /// something was hidden from it.
    pub fn emit(step: *Step, tree: *const Tree, body: Body, durability: Durability) Allocator.Error!void {
        const seq = tree.seq + step.emitted + @intFromBool(durability == .durable);

        if (durability == .durable) {
            try step.records.append(step.arena, .{ .tree = tree.id, .seq = seq, .body = body });
        }

        for (step.kernel.connections.keys(), step.kernel.connections.values()) |connection, state| {
            if (state.stage != .ready or !tree.admits(state.role)) continue;

            const projected = (try step.projectBody(body, state.role)) orelse {
                std.debug.assert(durability == .transient);

                continue;
            };

            try step.deliveries.append(step.arena, .{
                .connection = connection,
                .event = .{ .tree = tree.id, .seq = seq, .body = projected },
            });
        }

        if (durability == .durable) step.emitted += 1;
    }

    /// Counts the composed changes in the tree. Nothing after it may fail.
    pub fn commit(step: *Step, tree: *Tree) void {
        tree.seq += step.emitted;
        step.emitted = 0;
    }

    /// The event as `role` may see it, or null when it may not see it.
    fn projectBody(step: *const Step, body: Body, role: Role) Allocator.Error!?Body {
        switch (body) {
            .@"node.added" => |added| {
                return .{ .@"node.added" = .{ .node = try tree_zig.project(step.arena, added.node, role) } };
            },
            .@"generation.delta" => |delta| {
                if (!tree_zig.sees(role, delta.visibility)) return null;

                const view = step.delta.?;

                const sees_hidden = switch (role) {
                    .operator => true,
                    .participant => |id| id.eql(view.speaker),
                };

                if (sees_hidden) return body;

                var renumbered = delta;

                renumbered.part = view.open_index;

                return .{ .@"generation.delta" = renumbered };
            },
            .@"tree.created",
            .@"chat.created",
            .@"chat.moved",
            .@"generation.started",
            .@"generation.finished",
            .@"generation.canceled",
            .@"generation.failed",
            => return body,
        }
    }
};

pub fn requireOperator(role: Role) Refusal!void {
    if (role != .operator) return error.Forbidden;
}
