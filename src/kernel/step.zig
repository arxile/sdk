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

const Definition = @import("state/definition.zig").Definition;
const binding = @import("handle/binding.zig");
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
const Failure = protocol.failure.Failure;
const Input = kernel_zig.Input;
const Kernel = kernel_zig.Kernel;
const Moment = @import("context/macro.zig").Moment;
const Name = protocol.event.Name;
const Reference = protocol.model.Reference;
const Reply = protocol.command.Reply;
const Role = protocol.model.Role;
const Tree = tree_zig.Tree;

/// Why a command is refused, each a code of the protocol.
pub const Refusal = error{ Busy, Conflict, Forbidden, Full, InvalidParams, NotFound, Unbound };

/// Beside a refusal, the want of memory fails the step, and one that does
/// not know the versions of a definition or what some of them hold is done
/// again once it does.
pub const HandleError = Refusal || Allocator.Error || error{
    /// `refused` tells why, its code included.
    Refused,
    Unknown,
    Unread,
};

pub const Located = struct {
    tree: *Tree,
    chat: *Tree.Chat,
};

/// What a node is made of. All it points to is borrowed, and the node takes
/// a copy.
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
    /// The one allocation that holds what the node points to.
    block: []u8,

    /// Makes the node part of its tree and moves the head to it. It
    /// cannot fail, since `compose` reserved the room.
    pub fn attach(composed: Composed) void {
        const tree = composed.located.tree;

        tree.nodes.putAssumeCapacityNoClobber(composed.node.id, composed.node);
        tree.size += tree_zig.sizeOf(composed.node);
        composed.located.chat.head = composed.node.id;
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
    moment: Moment,
    carrier: Input.Carrier,
    /// The bodies that the command was given again with.
    read: ?[]const Input.Read = null,
    answer: ?Answer = null,
    /// What a refusal tells beside its code, set by who refuses. The code
    /// is that of the error that ends the step, but for `Refused`.
    refused: Failure = .{ .code = .failed },
    /// The definition that `Unknown` speaks of, set with it.
    unknown: ?Answer.Unknown = null,
    /// The versions that `Unread` speaks of, set with it.
    unread: []const Reference = &.{},
    /// The changes composed for the tree this step touches. The tree
    /// counts them at `commit`.
    emitted: u64 = 0,
    deliveries: std.ArrayList(kernel_zig.Delivery) = .empty,
    records: std.ArrayList(protocol.event.Event) = .empty,
    requests: std.ArrayList(effects.Request) = .empty,
    change: ?kernel_zig.Change = null,
    announcements: std.ArrayList(kernel_zig.Announcement) = .empty,

    pub fn init(kernel: *Kernel, arena: Allocator, input: Input) Step {
        return .{
            .kernel = kernel,
            .arena = arena,
            .ids = .init(input.now, input.entropy),
            .moment = .{ .time = input.now, .offset = input.offset, .seed = ids.seedOf(input.entropy) },
            .carrier = input.carrier,
            .read = switch (input.what) {
                .command => |sent| sent.read,
                .opened, .closed, .effect, .dropped => null,
            },
        };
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
        return step.dispatch(connection, command) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Refused => .{ .refused = step.refused },
            error.Unknown => .{ .unknown = step.unknown.? },
            error.Unread => {
                // A command that is given again and again would never end.
                std.debug.assert(step.read == null and step.unread.len != 0);

                return .{ .unread = step.unread };
            },
            else => |refusal| {
                step.refused.code = code(refusal);

                return .{ .refused = step.refused };
            },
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
            .@"chat.bind" => |params| .{ .@"chat.bind" = try binding.bind(step, role, params) },
            .@"node.append" => |params| .{ .@"node.append" = try session.nodeAppend(step, role, params) },
            .@"generation.start" => |params| .{ .@"generation.start" = try generation.start(step, role, params) },
            .@"generation.cancel" => |params| .{ .@"generation.cancel" = try generation.cancel(step, params) },
            .@"generation.preview" => |params| .{ .@"generation.preview" = try generation.preview(step, role, params) },
            .@"definition.put" => |params| .{ .@"definition.put" = try definition.put(step, params) },
            .@"definition.list" => return .{ .lookup = .definitions },
            .@"definition.read" => |params| return .{ .lookup = .{ .definition = params } },
            .@"definition.delete" => |params| .{ .@"definition.delete" = try definition.delete(step, params) },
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

    /// Finds what is known of a definition. Where nothing is, the step ends
    /// and the command is given again with it, or refused with `absent`
    /// when the storage has no such definition.
    pub fn definitionOf(step: *Step, id: protocol.id.DefinitionId, absent: Failure) error{Unknown}!*Definition {
        return step.kernel.definitions.getPtr(id) orelse {
            step.unknown = .{ .definition = id, .absent = absent };

            return error.Unknown;
        };
    }

    /// Finds what the versions of `references` hold, each in its place.
    /// Where the command was not given them yet, the step ends and the
    /// command is given again with all of them.
    pub fn bodiesOf(step: *Step, references: []const Reference) (error{Unread} || Allocator.Error)![]const Input.Read.Found {
        const read = step.read orelse {
            if (references.len == 0) return &.{};

            // Several may be bound to one version.
            var distinct: std.array_hash_map.Auto(Reference, void) = .empty;

            for (references) |reference| try distinct.put(step.arena, reference, {});

            step.unread = distinct.keys();

            return error.Unread;
        };

        const found = try step.arena.alloc(Input.Read.Found, references.len);

        for (references, found) |reference, *body| {
            body.* = for (read) |one| {
                if (std.meta.eql(one.reference, reference)) break one.found;
            } else .{ .lost = .failed };
        }

        return found;
    }

    /// Refuses a change of a chat that is generating, or whose head is not
    /// the one the client expects.
    pub fn expectIdle(step: *Step, chat: *const Tree.Chat, expect: protocol.id.NodeId) error{ Busy, Conflict }!void {
        if (chat.state != .idle) return error.Busy;

        if (!chat.head.eql(expect)) {
            step.refused.head = chat.head;

            return error.Conflict;
        }
    }

    /// Composes a node at the head of a chat: its copy of the draft, room
    /// for it among the nodes, and the events that tell of it and of the
    /// head moving to it. The tree changes only when the node is attached.
    pub fn compose(step: *Step, located: Located, draft: Draft) Allocator.Error!Composed {
        const tree = located.tree;
        const owned = tree.arena.allocator();

        try tree.nodes.ensureUnusedCapacity(tree.gpa, 1);

        // Nothing else is taken from the arena of the tree until the node
        // is attached, so the copy stays the allocation made last and can
        // be given back.
        const node = try tree_zig.own(owned, @as(protocol.model.Node, .{
            .id = step.fresh(protocol.id.NodeId, tree.nodes),
            .parent = located.chat.head,
            .author = draft.author,
            .parts = draft.parts,
            .created = step.moment.time,
            .origin = .plain,
            .incomplete = draft.incomplete,
            .provenance = draft.provenance,
        }));
        errdefer owned.free(node.block);

        try step.emit(tree, .@"node.added", .{ .node = node.value });
        try step.emit(tree, .@"chat.moved", .{ .chat = located.chat.id, .head = node.value.id });

        return .{ .located = located, .node = node.value, .block = node.block };
    }

    /// The number that the next change of `tree` takes.
    pub fn next(step: *const Step, tree: *const Tree) u64 {
        return tree.seq + step.emitted + 1;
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
        const seq: u64 = if (changes) step.next(tree) else tree.seq + step.emitted;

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
    /// every event that goes through `emit`, so none is ever withheld. A
    /// participant gets each member by its name and none by default, so
    /// that one an event gains stays here until someone decides who sees
    /// it.
    fn projectData(step: *const Step, comptime name: Name, data: Data(name), role: Role) Allocator.Error!Data(name) {
        if (role == .operator) return data;

        return switch (name) {
            // Where the host is, is not told to a participant.
            .@"tree.created" => .{ .participants = data.participants, .root = try tree_zig.project(step.arena, data.root, role), .offset = null },
            .@"chat.created" => .{ .chat = tree_zig.projectChat(data.chat, role) },
            .@"chat.moved" => .{ .chat = data.chat, .head = data.head },
            // Whose binding changed is as little for a participant to know
            // as what it holds.
            .@"chat.bound" => .{ .chat = data.chat, .participant = null, .binding = null },
            .@"node.added" => .{ .node = try tree_zig.project(step.arena, data.node, role) },
            .@"generation.started" => .{ .generation = data.generation, .chat = data.chat, .as = data.as },
            .@"generation.delta" => comptime unreachable,
            .@"generation.finished" => .{ .generation = data.generation, .node = data.node, .cut = data.cut },
            .@"generation.canceled" => .{ .generation = data.generation, .node = data.node },
            // The words of a provider may name an account, a model, or a
            // limit, which is the operator's to know. Everyone learns the
            // category.
            .@"generation.failed" => .{ .generation = data.generation, .category = data.category, .node = data.node, .message = null },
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
        .@"chat.bound",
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
        // It names what a character knows and how much a request may hold.
        .@"chat.bind",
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

/// How a client is told of a refusal.
pub fn code(refusal: Refusal) protocol.failure.Code {
    return switch (refusal) {
        error.Busy => .busy,
        error.Conflict => .conflict,
        error.Forbidden => .forbidden,
        error.Full => .full,
        error.InvalidParams => .invalid_params,
        error.NotFound => .not_found,
        error.Unbound => .unbound,
    };
}

/// The tree as `role` may find it. A tree that does not admit the role
/// looks as if it did not exist, so that its ids tell nothing.
fn admitted(found: ?*Tree, role: Role) error{NotFound}!*Tree {
    const tree = found orelse return error.NotFound;

    if (!tree.admits(role)) return error.NotFound;

    return tree;
}
