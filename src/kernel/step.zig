// SPDX-License-Identifier: MPL-2.0

//! One step of the kernel: what a handler needs to check a command, to
//! compose events, and to commit.
//!
//! A handler does everything that can fail first, composing its events
//! along the way, and changes the state last, with operations that cannot
//! fail. A step that fails therefore leaves the state as it was.

const std = @import("std");
const effects = @import("effects");
const protocol = @import("protocol");

const definition = @import("handle/definition.zig");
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
const Name = protocol.event.Name;
const Reply = protocol.command.Reply;
const Role = protocol.model.Role;
const Tree = tree_zig.Tree;

/// Why a command is refused, each a code of the protocol, and the want of
/// memory, which fails the step.
pub const HandleError = error{ Busy, Conflict, Forbidden, Full, InvalidParams, NotFound } || Allocator.Error;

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
    /// Set for a node that a generation adds.
    provenance: ?protocol.model.Provenance = null,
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

/// Text added to one part of a generation, as the kernel knows it. Where a
/// receiver finds the part depends on what the receiver sees, so a delta
/// becomes a body of the protocol for each receiver and not before.
pub const Delta = struct {
    generation: protocol.id.GenerationId,
    speaker: protocol.id.ParticipantId,
    /// The index of the part among all the parts of the node.
    part: u32,
    /// The index of the part among the open parts; null for a hidden
    /// part, which the speaker and the operators alone see.
    open: ?u32,
    text: []const u8,
};

pub const Step = struct {
    kernel: *Kernel,
    arena: Allocator,
    ids: ids.Source,
    now: i64,
    answer: ?Answer = null,
    /// What a `Conflict` reports, set with it alone.
    conflict: Conflict = .{},
    /// The changes composed for the tree this step touches. The tree
    /// counts them at `commit`.
    emitted: u64 = 0,
    deliveries: std.ArrayList(kernel_zig.Delivery) = .empty,
    records: std.ArrayList(protocol.event.Event) = .empty,
    requests: std.ArrayList(effects.Request) = .empty,
    change: ?kernel_zig.Change = null,
    announcements: std.ArrayList(kernel_zig.Announcement) = .empty,

    pub const Conflict = struct {
        head: ?protocol.id.NodeId = null,
        version: ?protocol.id.VersionId = null,
    };

    pub fn init(kernel: *Kernel, arena: Allocator, now: i64, entropy: [ids.entropy_len]u8) Step {
        return .{ .kernel = kernel, .arena = arena, .ids = .init(now, entropy), .now = now };
    }

    pub fn output(step: *const Step) kernel_zig.Output {
        return .{
            .answer = step.answer,
            .deliveries = step.deliveries.items,
            .records = step.records.items,
            .effects = step.requests.items,
            .change = step.change,
            .announcements = step.announcements.items,
        };
    }

    pub fn run(step: *Step, connection: ConnectionId, command: Command) Allocator.Error!Answer {
        return step.dispatch(connection, command) catch |err| {
            const code: protocol.failure.Code = switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Forbidden => .forbidden,
                error.NotFound => .not_found,
                error.Conflict => .conflict,
                error.Busy => .busy,
                error.Full => .full,
                error.InvalidParams => .invalid_params,
            };

            return .{ .refused = .{ .code = code, .head = step.conflict.head, .version = step.conflict.version } };
        };
    }

    fn dispatch(step: *Step, connection: ConnectionId, command: Command) HandleError!Answer {
        const state = step.kernel.connections.getPtr(connection) orelse return error.Forbidden;
        const role = state.role;

        // A connection settles the version before anything else, and once.
        if ((state.stage == .greeting) != (command == .hello)) return error.Forbidden;

        switch (sender(command)) {
            .anyone => {},
            .operator => if (role != .operator) return error.Forbidden,
        }

        const reply: Reply = switch (command) {
            .hello => |params| .{ .hello = try session.hello(state, params) },
            .@"tree.create" => |params| .{ .@"tree.create" = try session.treeCreate(step, params) },
            .@"tree.list" => return .{ .lookup = .list },
            .@"tree.open" => |params| if (step.kernel.trees.contains(params.tree))
                .{ .@"tree.open" = .{} }
            else
                return .{ .lookup = .{ .open = params.tree } },
            .@"tree.read" => |params| .{ .@"tree.read" = try session.treeRead(step, role, params) },
            .@"chat.read" => |params| .{ .@"chat.read" = try session.chatRead(step, role, params) },
            .@"chat.move" => |params| .{ .@"chat.move" = try session.chatMove(step, role, params) },
            .@"node.append" => |params| .{ .@"node.append" = try session.nodeAppend(step, role, params) },
            .@"generation.start" => |params| .{ .@"generation.start" = try generation.start(step, role, params) },
            .@"generation.cancel" => |params| .{ .@"generation.cancel" = try generation.cancel(step, params) },
            .@"generation.preview" => |params| .{ .@"generation.preview" = try generation.preview(step, role, params) },
            .@"definition.put" => |params| reply: {
                if (params.definition) |id| {
                    if (!step.kernel.definitions.contains(id)) return .{ .lookup = .{ .versions = id } };
                }

                break :reply .{ .@"definition.put" = try definition.put(step, params) };
            },
            .@"definition.list" => return .{ .lookup = .definitions },
            .@"definition.read" => |params| return .{ .lookup = .{ .definition = params } },
            .@"definition.delete" => |params| if (step.kernel.definitions.contains(params.definition))
                .{ .@"definition.delete" = try definition.delete(step, params) }
            else
                return .{ .lookup = .{ .versions = params.definition } },
        };

        return .{ .reply = reply };
    }

    /// Tells every operator of what belongs to no tree.
    pub fn notify(step: *Step, notice: protocol.notice.Notice) Allocator.Error!void {
        for (step.kernel.connections.keys(), step.kernel.connections.values()) |connection, state| {
            if (state.stage != .ready or state.role != .operator) continue;

            try step.announcements.append(step.arena, .{ .connection = connection, .notice = notice });
        }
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

    /// Finds a tree for `role`.
    pub fn find(step: *Step, role: Role, id: protocol.id.TreeId) error{NotFound}!*Tree {
        return admitted(step.kernel.trees.get(id), role);
    }

    /// Finds a chat for `role`.
    pub fn locate(step: *Step, role: Role, id: protocol.id.ChatId) error{NotFound}!Located {
        const tree = try admitted(step.kernel.chats.get(id), role);

        return .{ .tree = tree, .chat = tree.chats.getPtr(id).? };
    }

    /// Refuses a change of a chat that is generating, or whose head is not
    /// the one the client expects.
    pub fn expectIdle(step: *Step, chat: *const Tree.Chat, expect: protocol.id.NodeId) error{ Busy, Conflict }!void {
        if (chat.state != .idle) return error.Busy;

        if (!chat.chat.head.eql(expect)) {
            step.conflict.head = chat.chat.head;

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
            .provenance = draft.provenance,
        };

        try step.emit(tree, .@"node.added", .{ .node = node });
        try step.emit(tree, .@"chat.moved", .{ .chat = located.chat.chat.id, .head = node.id });

        return .{ .located = located, .node = node, .size = copy.size, .block = copy.block };
    }

    /// Composes an event of `tree` for every connection that may see it.
    /// Only a durable event takes a number, and every admitted connection
    /// receives every durable event, so that a receiver sees no gap where
    /// something was hidden from it.
    pub fn emit(
        step: *Step,
        tree: *const Tree,
        comptime name: Name,
        data: Data(name),
    ) Allocator.Error!void {
        if (name == .@"generation.delta") {
            @compileError("each receiver counts the parts of a delta anew, which `emitDelta` does");
        }

        const changes = comptime durable(name);
        const seq: u64 = tree.seq + step.emitted + @intFromBool(changes);

        if (changes) {
            try step.records.append(step.arena, .{ .tree = tree.id, .seq = seq, .body = @unionInit(Body, @tagName(name), data) });
        }

        for (step.kernel.connections.keys(), step.kernel.connections.values()) |connection, state| {
            if (!receives(tree, state)) continue;

            const seen = try step.projectData(name, data, state.role);

            try step.deliveries.append(step.arena, .{
                .connection = connection,
                .event = .{ .tree = tree.id, .seq = seq, .body = @unionInit(Body, @tagName(name), seen) },
            });
        }

        if (changes) step.emitted += 1;
    }

    /// Composes a delta of a generation in `tree` for every connection
    /// that may see its part. It changes nothing, so it takes no number
    /// and goes under that of the last change.
    pub fn emitDelta(step: *Step, tree: *const Tree, delta: Delta) Allocator.Error!void {
        const seq: u64 = tree.seq + step.emitted;

        const visibility: protocol.model.Visibility = if (delta.open == null)
            .{ .only = try step.arena.dupe(protocol.id.ParticipantId, &.{delta.speaker}) }
        else
            .all;

        for (step.kernel.connections.keys(), step.kernel.connections.values()) |connection, state| {
            if (!receives(tree, state)) continue;

            const sees_hidden = switch (state.role) {
                .operator => true,
                .participant => |id| id.eql(delta.speaker),
            };

            // A receiver that sees the hidden parts counts every part.
            // Another counts the open ones, as it will find them in the
            // node, and hears nothing of a hidden part.
            const part = if (sees_hidden) delta.part else delta.open orelse continue;

            try step.deliveries.append(step.arena, .{
                .connection = connection,
                .event = .{ .tree = tree.id, .seq = seq, .body = .{ .@"generation.delta" = .{
                    .generation = delta.generation,
                    .part = part,
                    .visibility = visibility,
                    .text = delta.text,
                } } },
            });
        }
    }

    /// Counts the composed changes in the tree. Nothing after it may fail.
    pub fn commit(step: *Step, tree: *Tree) void {
        tree.seq += step.emitted;
        step.emitted = 0;
    }

    /// The event as `role` sees it. Every admitted connection receives
    /// every event that goes through `emit`, so none is ever withheld.
    fn projectData(step: *const Step, comptime name: Name, data: Data(name), role: Role) Allocator.Error!Data(name) {
        return switch (name) {
            .@"node.added" => .{ .node = try tree_zig.project(step.arena, data.node, role) },
            // The words of a provider may name an account, a model, or a
            // limit, which is the operator's to know. Everyone learns the
            // category.
            .@"generation.failed" => .{
                .generation = data.generation,
                .category = data.category,
                .node = data.node,
                .message = if (role == .operator) data.message else null,
            },
            .@"generation.delta" => comptime unreachable,
            .@"tree.created",
            .@"chat.created",
            .@"chat.moved",
            .@"generation.started",
            .@"generation.finished",
            .@"generation.canceled",
            => data,
        };
    }
};

/// What an event of one name carries.
fn Data(comptime name: Name) type {
    return @FieldType(Body, @tagName(name));
}

/// Whether an event changes its tree: it is numbered, stored, and sent.
/// Any other tells the course of something whose result such events
/// record, and is sent only, under the number of the last change.
pub fn durable(name: Name) bool {
    return switch (name) {
        .@"tree.created",
        .@"chat.created",
        .@"chat.moved",
        .@"node.added",
        => true,
        .@"generation.started",
        .@"generation.delta",
        .@"generation.finished",
        .@"generation.canceled",
        .@"generation.failed",
        => false,
    };
}

/// Whether a connection hears of what happens in `tree`: it has greeted,
/// and the tree admits its role.
fn receives(tree: *const Tree, connection: kernel_zig.Connection) bool {
    return connection.stage == .ready and tree.admits(connection.role);
}

/// Who may send a command.
const Sender = enum {
    /// Any connection. What it may touch is checked where the thing is
    /// found, and what it may write, where the handler knows the author.
    anyone,
    operator,
};

/// The one place that says who may send each command.
fn sender(name: protocol.command.Name) Sender {
    return switch (name) {
        .hello,
        .@"tree.read",
        .@"chat.read",
        .@"node.append",
        => .anyone,
        .@"tree.create",
        // Whom a tree admits is known once it is open.
        .@"tree.list",
        .@"tree.open",
        .@"chat.move",
        .@"generation.start",
        .@"generation.cancel",
        // The counts of a preview measure what its speaker sees, hidden
        // parts included.
        .@"generation.preview",
        // A card holds what its character knows and another must not.
        .@"definition.put",
        .@"definition.list",
        .@"definition.read",
        .@"definition.delete",
        => .operator,
    };
}

/// The tree as `role` may find it. A tree that does not admit the role
/// looks as if it did not exist, so that its ids tell nothing.
fn admitted(found: ?*Tree, role: Role) error{NotFound}!*Tree {
    const tree = found orelse return error.NotFound;

    if (!tree.admits(role)) return error.NotFound;

    return tree;
}
