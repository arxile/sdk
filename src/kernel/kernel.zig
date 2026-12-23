// SPDX-License-Identifier: MPL-2.0

//! The kernel and what it exchanges with the runtime layer in one step.

const std = @import("std");
const effects = @import("effects");
const protocol = @import("protocol");

const Definition = @import("state/definition.zig").Definition;
const Generation = @import("state/generation.zig").Generation;
const Step = @import("step.zig").Step;
const Tree = @import("state/tree.zig").Tree;
const generation = @import("handle/generation.zig");
const ids = @import("ids.zig");
const session = @import("handle/session.zig");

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
    /// The bytes of a name of a participant, a chat, or a version, and of the
    /// nickname on a card, which is passed over when it is longer.
    name_len: usize = 256,
    /// The parts of one node.
    parts: usize = 32,
    /// The bytes of the text of one part a client sends, and of what its
    /// macros make of it, those they throw away included.
    text_len: usize = 1 << 20,
    /// The most nodes one `chat.read` returns.
    read: usize = 1024,
    /// The bytes of text one generation may produce.
    generated_len: usize = 8 << 20,
    /// The nodes of one tree.
    nodes: usize = 1 << 20,
    /// The bytes of text in the nodes of one tree, and of what they say of
    /// how they were made. A generation that began under the bound may end
    /// above it by what it produced.
    tree_len: usize = 256 << 20,
    /// The share of a budget held back while a count in it is an estimate,
    /// in thousandths and at most a thousand.
    margin: u32 = 100,
    /// The messages that may stand after a text of a definition that stands
    /// among them. What such a text precedes is sent anew with every
    /// request, for a provider keeps only what comes before it.
    depth: u32 = 32,
    /// The bytes that the texts of the definitions may come to in one
    /// request, those that their macros throw away included. More is more
    /// than any window holds.
    prompt_len: usize = 16 << 20,
    /// The bytes of what a provider says of a fault that a client is
    /// shown; the rest is cut off.
    fault_len: usize = 1024,
    /// The bytes of one version of a definition as the protocol writes it.
    /// A client puts again what it read, so the host leaves room for the
    /// rest of the command in what it takes for one message.
    definition_len: usize = 12 << 20,
    /// The elements of all lists in one version, such as the entries of a
    /// lorebook and their keys.
    elements: usize = 1 << 18,
    /// The versions of one definition.
    versions: usize = 1024,
    /// The versions that the bindings of one chat name together.
    references: usize = 256,
};

pub const Input = struct {
    /// Milliseconds since the Unix epoch.
    now: i64,
    /// The minutes that the local time of the host is ahead of UTC.
    offset: i32,
    /// Fresh for every step: the ids the step creates derive from it, and
    /// the seed of its chances.
    entropy: [ids.entropy_len]u8,
    /// What carries the call of a generation that starts now. The host may
    /// change it from one step to the next.
    carrier: Carrier,
    what: What,

    pub const Carrier = struct {
        /// As a node remembers it. The names are text, and outlive the
        /// kernel.
        named: protocol.model.Carrier,
        /// Counts a turn for the format that will carry it. It is pure, so
        /// a step that calls it stays a function of its input.
        measure: effects.format.Measure,
    };

    pub const What = union(enum) {
        opened: Opened,
        closed: ConnectionId,
        command: Sent,
        effect: effects.Result,
        /// The storage did not take the last change of the tree, so what
        /// the state holds of it is not what is kept.
        dropped: protocol.id.TreeId,
    };

    pub const Opened = struct {
        connection: ConnectionId,
        /// The role the runtime layer established for the connection.
        role: protocol.model.Role,
    };

    pub const Sent = struct {
        connection: ConnectionId,
        command: protocol.command.Command,
        /// What was found of the versions that the kernel asked for when it
        /// was given the command before. Null when it was not.
        read: ?[]const Read = null,
    };

    /// A version whose body a command needs.
    pub const Read = struct {
        reference: protocol.model.Reference,
        found: Found,

        pub const Found = union(enum) {
            /// It outlives what the step yields.
            body: *const protocol.definition.Body,
            /// Why it cannot be had.
            lost: protocol.failure.Code,
        };
    };
};

pub const Answer = union(enum) {
    reply: protocol.command.Reply,
    refused: protocol.failure.Failure,
    /// The command is allowed, and only the storage can answer it.
    lookup: Lookup,
    /// Which versions a definition has is not in the state. The kernel is
    /// told with `know` and is then given the same command again.
    unknown: Unknown,
    /// The command needs what these versions hold, which the state never
    /// has. Each is named once. The kernel is given the same command again
    /// with all of them, and asks for no more.
    unread: []const protocol.model.Reference,

    pub const Unknown = struct {
        definition: protocol.id.DefinitionId,
        /// What the command is refused with when the storage has no such
        /// definition.
        absent: protocol.failure.Failure,
    };

    pub const Lookup = union(enum) {
        /// The trees the storage holds.
        list,
        /// A tree that is not in the state, for a `Restore` to bring in.
        open: protocol.id.TreeId,
        /// The definitions the storage holds.
        definitions,
        /// A version of a definition, with its body.
        definition: protocol.command.Command.DefinitionRead,
    };
};

/// What a step did to a definition. A step that has one has no records.
pub const Change = union(enum) {
    added: Added,
    removed: Removed,

    pub const Added = struct {
        definition: protocol.id.DefinitionId,
        version: protocol.definition.Version,
    };

    pub const Removed = struct {
        definition: protocol.id.DefinitionId,
        /// Null for all of them.
        version: ?protocol.id.VersionId,
    };
};

pub const Announcement = struct {
    connection: ConnectionId,
    notice: protocol.notice.Notice,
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
    /// Stored as the records are, before anything is published.
    change: ?Change = null,
    announcements: []const Announcement = &.{},
};

pub const Kernel = struct {
    gpa: Allocator,
    limits: Limits,
    connections: std.array_hash_map.Auto(ConnectionId, Connection) = .empty,
    trees: std.array_hash_map.Auto(protocol.id.TreeId, *Tree) = .empty,
    /// The tree of each chat and of each participant.
    chats: std.array_hash_map.Auto(protocol.id.ChatId, *Tree) = .empty,
    participants: std.array_hash_map.Auto(protocol.id.ParticipantId, *Tree) = .empty,
    generations: std.array_hash_map.Auto(protocol.id.GenerationId, *Generation) = .empty,
    /// The definitions a command asked for. One that is not here is read
    /// from the storage.
    definitions: std.array_hash_map.Auto(protocol.id.DefinitionId, Definition) = .empty,

    pub fn init(gpa: Allocator, limits: Limits) Kernel {
        return .{ .gpa = gpa, .limits = limits };
    }

    pub fn deinit(kernel: *Kernel) void {
        for (kernel.generations.values()) |running| running.destroy(kernel.gpa);
        for (kernel.trees.values()) |tree| tree.destroy();
        for (kernel.definitions.values()) |*definition| definition.deinit(kernel.gpa);

        kernel.definitions.deinit(kernel.gpa);
        kernel.generations.deinit(kernel.gpa);
        kernel.participants.deinit(kernel.gpa);
        kernel.chats.deinit(kernel.gpa);
        kernel.trees.deinit(kernel.gpa);
        kernel.connections.deinit(kernel.gpa);
    }

    /// Takes one input and yields what follows from it. When it fails,
    /// the state is as it was.
    pub fn step(kernel: *Kernel, arena: Allocator, input: Input) Allocator.Error!Output {
        var work: Step = .init(kernel, arena, input);

        switch (input.what) {
            // A connection keeps the role it was opened with, so an id that
            // the runtime layer repeats grants nothing.
            .opened => |opened| _ = try kernel.connections.getOrPutValue(kernel.gpa, opened.connection, .{
                .role = opened.role,
                .stage = .greeting,
            }),
            .closed => |connection| _ = kernel.connections.orderedRemove(connection),
            .command => |sent| work.answer = try work.run(sent),
            .effect => |result| try generation.report(&work, result),
            .dropped => |tree| try session.drop(&work, tree),
        }

        return work.output();
    }

    /// Takes a tree into the state, with its chats and its participants,
    /// whose ids the state does not have. When it fails, the state is as it
    /// was.
    pub fn adopt(kernel: *Kernel, tree: *Tree) Allocator.Error!void {
        try kernel.trees.ensureUnusedCapacity(kernel.gpa, 1);
        try kernel.chats.ensureUnusedCapacity(kernel.gpa, tree.chats.count());
        try kernel.participants.ensureUnusedCapacity(kernel.gpa, tree.participants.count());

        kernel.trees.putAssumeCapacityNoClobber(tree.id, tree);

        for (tree.chats.keys()) |chat| kernel.chats.putAssumeCapacityNoClobber(chat, tree);
        for (tree.participants.keys()) |participant| kernel.participants.putAssumeCapacityNoClobber(participant, tree);
    }

    /// Tells which versions the storage has of a definition that is not in
    /// the state. When it fails, the state is as it was.
    pub fn know(
        kernel: *Kernel,
        id: protocol.id.DefinitionId,
        kind: protocol.definition.Kind,
        labels: []const protocol.definition.Label,
    ) Allocator.Error!void {
        std.debug.assert(labels.len != 0 and !kernel.definitions.contains(id));

        var definition: Definition = .{ .kind = kind };
        errdefer definition.deinit(kernel.gpa);

        try definition.versions.ensureTotalCapacity(kernel.gpa, labels.len);

        for (labels) |label| definition.versions.putAssumeCapacityNoClobber(label.id, {});

        try kernel.definitions.put(kernel.gpa, id, definition);
    }

    /// Lets go of what is known of a definition, which is then read again.
    /// One that is not known is passed over.
    pub fn forget(kernel: *Kernel, id: protocol.id.DefinitionId) void {
        var entry = kernel.definitions.fetchOrderedRemove(id) orelse return;

        entry.value.deinit(kernel.gpa);
    }

    /// Tells that the request of a generation ended with the reply of
    /// `node`, for the provider to go on in, which the node that it adds
    /// will say. A generation that has ended is passed over, and so is a
    /// node that is no reply of the speaker cut short.
    pub fn resumed(kernel: *Kernel, id: protocol.id.GenerationId, node: protocol.id.NodeId) void {
        const running = kernel.generations.get(id) orelse return;
        const reply = running.tree.nodes.get(node) orelse return;
        const author = reply.author orelse return;

        if (reply.incomplete and author.eql(running.speaker)) running.made.resumes = node;
    }

    /// A hash of the whole state, by which a test tells that a step
    /// changed nothing.
    pub const fingerprint = @import("fingerprint.zig").fingerprint;
};
