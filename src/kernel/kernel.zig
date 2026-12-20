// SPDX-License-Identifier: MPL-2.0

//! The kernel and what it exchanges with the runtime layer in one step.

const std = @import("std");
const protocol = @import("protocol");
const effects = @import("effects");

const ids = @import("ids.zig");
const generation = @import("handle/generation.zig");
const Generation = @import("state/generation.zig").Generation;
const Step = @import("step.zig").Step;
const Tree = @import("state/tree.zig").Tree;

const Allocator = std.mem.Allocator;

/// Names the connection of a client. The runtime layer chooses it.
pub const ConnectionId = enum(u32) { _ };

pub const Connection = struct {
    /// The runtime layer grants the role when it opens the connection; a
    /// client cannot choose or change it.
    role: protocol.model.Role,
    stage: Stage,

    pub const Stage = enum {
        /// Only `hello` is accepted.
        greeting,
        ready,
    };
};

/// The bounds of what the kernel takes from outside and keeps. The host
/// sets them for the memory it has.
pub const Limits = struct {
    participants: usize = 64,
    /// The bytes of a name of a participant or a chat.
    name_len: usize = 256,
    /// The parts of one node.
    parts: usize = 32,
    /// The bytes of the text of one part a client sends.
    text_len: usize = 1 << 20,
    /// The most nodes one `chat.read` returns.
    read: usize = 1024,
    /// The bytes of text one generation may produce.
    generated_len: usize = 8 << 20,
    /// The nodes of one tree.
    nodes: usize = 1 << 20,
    /// The bytes of text in the nodes of one tree. A generation that began
    /// under the bound may end above it by what it produced.
    tree_len: usize = 256 << 20,
};

pub const Input = struct {
    /// Milliseconds since the Unix epoch.
    now: i64,
    /// Fresh for every step: the ids the step creates derive from it.
    entropy: [ids.entropy_len]u8,
    what: What,

    pub const What = union(enum) {
        opened: Opened,
        closed: ConnectionId,
        command: Sent,
        effect: effects.Result,
    };

    pub const Opened = struct {
        connection: ConnectionId,
        /// The role the runtime layer established for the connection.
        role: protocol.model.Role,
    };

    pub const Sent = struct {
        connection: ConnectionId,
        command: protocol.command.Command,
    };
};

pub const Answer = union(enum) {
    reply: protocol.command.Reply,
    refused: protocol.failure.Failure,
};

pub const Delivery = struct {
    connection: ConnectionId,
    event: protocol.event.Event,
};

/// What one step yields. It points into the state, the input, and the
/// arena of the step, and holds until the next step.
pub const Output = struct {
    /// The answer to a command; null for any other input.
    answer: ?Answer = null,
    /// Each event is projected for the connection it goes to.
    deliveries: []const Delivery = &.{},
    /// The events that change a tree, as an operator sees them. The
    /// runtime layer stores them before it publishes anything else of the
    /// step. Their numbers have no gaps.
    records: []const protocol.event.Event = &.{},
    effects: []const effects.Request = &.{},
};

pub const Kernel = struct {
    gpa: Allocator,
    limits: Limits,
    connections: std.AutoArrayHashMapUnmanaged(ConnectionId, Connection) = .empty,
    trees: std.AutoArrayHashMapUnmanaged(protocol.id.TreeId, *Tree) = .empty,
    /// The tree of each chat and of each participant.
    chats: std.AutoArrayHashMapUnmanaged(protocol.id.ChatId, *Tree) = .empty,
    participants: std.AutoArrayHashMapUnmanaged(protocol.id.ParticipantId, *Tree) = .empty,
    generations: std.AutoArrayHashMapUnmanaged(protocol.id.GenerationId, *Generation) = .empty,

    pub fn init(gpa: Allocator, limits: Limits) Kernel {
        return .{ .gpa = gpa, .limits = limits };
    }

    pub fn deinit(kernel: *Kernel) void {
        for (kernel.generations.values()) |running| running.destroy(kernel.gpa);
        for (kernel.trees.values()) |tree| tree.destroy(kernel.gpa);

        kernel.generations.deinit(kernel.gpa);
        kernel.participants.deinit(kernel.gpa);
        kernel.chats.deinit(kernel.gpa);
        kernel.trees.deinit(kernel.gpa);
        kernel.connections.deinit(kernel.gpa);
    }

    /// Takes one input and yields what follows from it. When it fails,
    /// the state is as it was.
    pub fn step(kernel: *Kernel, arena: Allocator, input: Input) Allocator.Error!Output {
        var work: Step = .init(kernel, arena, input.now, input.entropy);

        switch (input.what) {
            .opened => |opened| try kernel.connections.put(kernel.gpa, opened.connection, .{
                .role = opened.role,
                .stage = .greeting,
            }),
            .closed => |connection| {
                _ = kernel.connections.orderedRemove(connection);
            },
            .command => |sent| work.answer = try work.run(sent.connection, sent.command),
            .effect => |result| try generation.report(&work, result),
        }

        return work.output();
    }

    /// A hash of the whole state, by which a test tells that a step
    /// changed nothing.
    pub fn fingerprint(kernel: *const Kernel) u64 {
        var hasher: std.hash.Wyhash = .init(0);

        for (kernel.connections.keys(), kernel.connections.values()) |connection, state| {
            mix(&hasher, @backingInt(connection));
            mix(&hasher, @backingInt(state.stage));
            mixRole(&hasher, state.role);
        }

        for (kernel.trees.values()) |tree| mixTree(&hasher, tree);

        for (kernel.chats.keys(), kernel.chats.values()) |chat, tree| {
            hasher.update(&chat.bytes);
            hasher.update(&tree.id.bytes);
        }

        for (kernel.participants.keys(), kernel.participants.values()) |participant, tree| {
            hasher.update(&participant.bytes);
            hasher.update(&tree.id.bytes);
        }

        for (kernel.generations.values()) |running| {
            hasher.update(&running.id.bytes);
            hasher.update(&running.tree.id.bytes);
            hasher.update(&running.chat.bytes);
            hasher.update(&running.speaker.bytes);
            mix(&hasher, running.size);

            for (running.parts.items) |part| {
                mix(&hasher, part.hidden);
                mixText(&hasher, part.text.items);
            }
        }

        return hasher.final();
    }
};

fn mix(hasher: *std.hash.Wyhash, value: anytype) void {
    hasher.update(std.mem.asBytes(&value));
}

/// The length goes first, so that two texts never hash as one.
fn mixText(hasher: *std.hash.Wyhash, text: []const u8) void {
    mix(hasher, text.len);
    hasher.update(text);
}

fn mixRole(hasher: *std.hash.Wyhash, role: protocol.model.Role) void {
    switch (role) {
        .operator => mix(hasher, @as(u8, 1)),
        .participant => |id| {
            mix(hasher, @as(u8, 2));
            hasher.update(&id.bytes);
        },
    }
}

fn mixTree(hasher: *std.hash.Wyhash, tree: *const Tree) void {
    hasher.update(&tree.id.bytes);
    hasher.update(&tree.root.bytes);
    mix(hasher, tree.seq);
    mix(hasher, tree.size);

    for (tree.participants.items) |participant| {
        hasher.update(&participant.id.bytes);
        mix(hasher, @backingInt(participant.kind));
        mixText(hasher, participant.name);
    }

    for (tree.chats.items) |chat| {
        hasher.update(&chat.chat.id.bytes);
        hasher.update(&chat.chat.head.bytes);
        mixText(hasher, chat.chat.name);

        switch (chat.state) {
            .idle => mix(hasher, @as(u8, 0)),
            .generating => |id| hasher.update(&id.bytes),
        }
    }

    for (tree.nodes.values()) |node| {
        hasher.update(&node.id.bytes);

        if (node.parent) |parent| hasher.update(&parent.bytes);
        if (node.author) |author| hasher.update(&author.bytes);

        mix(hasher, node.created);
        mix(hasher, node.incomplete);

        switch (node.origin) {
            .plain => mix(hasher, @as(u8, 0)),
            .edit_of, .copy_of => |source| {
                mix(hasher, @backingInt(node.origin));
                hasher.update(&source.bytes);
            },
        }

        for (node.parts) |part| {
            switch (part.visibility) {
                .all => mix(hasher, @as(u8, 0)),
                .only => |allowed| {
                    mix(hasher, allowed.len);

                    for (allowed) |id| hasher.update(&id.bytes);
                },
            }

            switch (part.content) {
                .text => |text| mixText(hasher, text),
            }
        }
    }
}
