// SPDX-License-Identifier: MPL-2.0

//! The way back of a tree from the records of its steps. The records come
//! from a file that anyone may have changed, so each is checked before it
//! is applied, and the tree joins the state when all of them held. The
//! limits of the host are not asked: a tree that was within them when it
//! was written opens under tighter ones, and only takes no more.

const std = @import("std");
const protocol = @import("protocol");

const Kernel = @import("../kernel.zig").Kernel;
const durable = @import("../step.zig").durable;
const tree_zig = @import("tree.zig");

const Allocator = std.mem.Allocator;
const Body = protocol.event.Body;
const ChatId = protocol.id.ChatId;
const Event = protocol.event.Event;
const NodeId = protocol.id.NodeId;
const ParticipantId = protocol.id.ParticipantId;
const Tree = tree_zig.Tree;
const TreeId = protocol.id.TreeId;
const model = protocol.model;

pub const Restore = struct {
    kernel: *Kernel,
    id: TreeId,
    /// Null until the record that creates the tree, and once the kernel
    /// has it.
    tree: ?*Tree = null,
    /// The records ended, and the tree they make can join the state.
    completed: bool = false,

    pub const Error = error{
        /// The records are not those of one tree that a kernel wrote.
        Damaged,
    } || Allocator.Error;

    /// The tree `id` is not in the state of `kernel`.
    pub fn init(kernel: *Kernel, id: TreeId) Restore {
        std.debug.assert(!kernel.trees.contains(id));

        return .{ .kernel = kernel, .id = id };
    }

    pub fn deinit(restore: *Restore) void {
        if (restore.tree) |tree| tree.destroy();
    }

    /// Takes the records of the next step and keeps nothing of them. After
    /// a failure nothing can follow but the end.
    pub fn take(restore: *Restore, records: []const Event) Error!void {
        std.debug.assert(!restore.completed);

        for (records) |record| {
            if (!record.tree.eql(restore.id)) return error.Damaged;

            const tree = restore.tree orelse {
                if (record.seq != 1 or record.body != .@"tree.created") return error.Damaged;

                try restore.create(record.body.@"tree.created");

                continue;
            };

            // The numbers of the changes have no gap.
            if (record.seq != tree.seq +| 1) return error.Damaged;

            switch (record.body) {
                .@"chat.created" => |data| try addChat(tree, data.chat, record.seq),
                .@"chat.moved" => |data| try moveChat(tree, data.chat, data.head),
                .@"chat.bound" => |data| try bindChat(tree, data, record.seq),
                .@"node.added" => |data| try addNode(tree, data.node, record.seq),
                // A tree is created once, by the first record.
                .@"tree.created" => return error.Damaged,
                inline else => |_, name| {
                    if (comptime durable(name)) @compileError("a tree stores `" ++ @tagName(name) ++ "`, and no restore takes it back");

                    return error.Damaged;
                },
            }

            tree.seq = record.seq;
        }
    }

    /// Takes the end of the records and checks what only the whole tree
    /// can tell.
    pub fn complete(restore: *Restore) error{Damaged}!void {
        const tree = restore.tree orelse return error.Damaged;

        if (tree.chats.count() == 0) return error.Damaged;

        // An id belongs to one tree. A file that was copied by hand and
        // given another name would bring the same ones twice.
        for (tree.chats.keys()) |id| {
            if (restore.kernel.chats.contains(id)) return error.Damaged;
        }

        for (tree.participants.keys()) |id| {
            if (restore.kernel.participants.contains(id)) return error.Damaged;
        }

        restore.completed = true;
    }

    /// Puts a completed tree into the state of the kernel, which was not
    /// stepped since the start. When it fails, the state is as it was.
    pub fn commit(restore: *Restore) Allocator.Error!void {
        std.debug.assert(restore.completed);

        try restore.kernel.adopt(restore.tree.?);

        restore.tree = null;
    }

    fn create(restore: *Restore, data: Body.TreeCreated) Error!void {
        const gpa = restore.kernel.gpa;
        const root = data.root;

        const bare = root.parent == null and root.author == null and root.parts.len == 0 and
            root.origin == .plain and !root.incomplete and root.provenance == null;

        if (!bare or data.participants.len == 0) return error.Damaged;

        const tree: *Tree = try .create(gpa, restore.id, root.id, root.created, data.offset);

        restore.tree = tree;

        const owned = tree.arena.allocator();

        try tree.participants.ensureTotalCapacity(gpa, data.participants.len);

        for (data.participants) |participant| {
            if (!tree_zig.isText(participant.name) or tree.participants.contains(participant.id)) return error.Damaged;

            const copy = try tree_zig.own(owned, model.Participant, participant);

            tree.participants.putAssumeCapacityNoClobber(participant.id, copy.value);
        }

        tree.seq = 1;
    }

    /// `seq` is the number of the change that brought the chat.
    fn addChat(tree: *Tree, chat: model.Chat, seq: u64) Error!void {
        if (!tree_zig.isText(chat.name) or !tree.nodes.contains(chat.head)) return error.Damaged;

        const name = try tree.arena.allocator().dupe(u8, chat.name);
        const added = try tree.chats.getOrPutValue(tree.gpa, chat.id, .{ .id = chat.id, .name = name, .head = chat.head });

        if (added.found_existing) return error.Damaged;

        // Only a receiver that is no operator is told of none.
        const bindings = chat.bindings orelse return error.Damaged;

        if (!try soundBindings(tree, bindings, seq)) return error.Damaged;

        for (bindings) |bound| try setBinding(tree, added.value_ptr, bound);
    }

    fn moveChat(tree: *Tree, id: ChatId, head: NodeId) error{Damaged}!void {
        const moved = tree.chats.getPtr(id) orelse return error.Damaged;

        if (!tree.nodes.contains(head)) return error.Damaged;

        moved.head = head;
    }

    /// `seq` is the number of the change that set the binding.
    fn bindChat(tree: *Tree, data: Body.ChatBound, seq: u64) Error!void {
        const chat = tree.chats.getPtr(data.chat) orelse return error.Damaged;

        const bound: model.Bound = .{
            .participant = data.participant orelse return error.Damaged,
            .seq = seq,
            .binding = data.binding orelse return error.Damaged,
        };

        if (!try soundBindings(tree, &.{bound}, seq)) return error.Damaged;

        try setBinding(tree, chat, bound);
    }

    fn setBinding(tree: *Tree, chat: *Tree.Chat, bound: model.Bound) Allocator.Error!void {
        try chat.bindings.ensureUnusedCapacity(tree.gpa, 1);

        chat.bind(tree.gpa, try tree_zig.own(tree.gpa, model.Bound, bound));
    }

    /// Whether `bindings` can be what participants of the tree were bound to
    /// at the change `seq`, each by itself and by that change or one before.
    fn soundBindings(tree: *const Tree, bindings: []const model.Bound, seq: u64) Allocator.Error!bool {
        var seen: std.array_hash_map.Auto(ParticipantId, void) = .empty;
        defer seen.deinit(tree.gpa);

        for (bindings) |bound| {
            const participant = tree.participants.get(bound.participant) orelse return false;

            if (bound.seq > seq or (try seen.getOrPut(tree.gpa, bound.participant)).found_existing) return false;
            if (!try tree_zig.soundBinding(tree.gpa, participant.kind, bound.binding)) return false;
        }

        return true;
    }

    /// `seq` is the number of the change that added the node.
    fn addNode(tree: *Tree, node: model.Node, seq: u64) Error!void {
        if (!sound(tree, node)) return error.Damaged;
        if (node.provenance) |made| if (!try soundProvenance(tree, made, node.author.?, seq)) return error.Damaged;

        const owned = try tree_zig.own(tree.arena.allocator(), model.Node, node);

        try tree.nodes.put(tree.gpa, node.id, owned.value);

        tree.size += tree_zig.sizeOf(node);
    }

    /// Whether a node of `author` can have been made so.
    fn soundProvenance(tree: *const Tree, made: model.Provenance, author: ParticipantId, seq: u64) Allocator.Error!bool {
        inline for (comptime tree_zig.fields(model.Provenance)) |field| switch (field) {
            .bindings => if (made.bindings) |bindings| {
                // The author is shown them all.
                for (bindings) |bound| {
                    if (!tree_zig.serves(bound, author)) return false;
                }

                if (!try soundBindings(tree, bindings, seq)) return false;
            },
            .carrier => if (made.carrier) |carrier| {
                if (!tree_zig.soundCarrier(carrier)) return false;
            },
            .first => if (made.first) |first| {
                if (!tree.nodes.contains(first)) return false;
            },
            // Whether the reply lies on the way to the root is not asked:
            // that takes the whole way for each node, and one that lies
            // elsewhere is joined to nothing.
            .resumes => if (made.resumes) |resumed| {
                const reply = tree.nodes.get(resumed) orelse return false;

                if (!reply.incomplete or !(reply.author orelse return false).eql(author)) return false;
            },
            // Numbers, of which the state takes any.
            .assembler, .input, .moment => {},
        };

        return true;
    }

    /// Whether `node` may join the tree: it is new, all it names is there,
    /// and it holds what the kernel relies on in a node of its own.
    fn sound(tree: *const Tree, node: model.Node) bool {
        const parent = node.parent orelse return false;
        const author = node.author orelse return false;

        if (tree.nodes.contains(node.id) or !tree.nodes.contains(parent)) return false;
        if (!tree.participants.contains(author) or !tree_zig.soundParts(tree, node.parts)) return false;

        switch (node.origin) {
            .plain => {},
            .copy_of, .edit_of => |source| if (!tree.nodes.contains(source)) return false,
        }

        // The assembly of a request counts on a generated node being seen
        // by the participant that spoke it.
        return node.provenance == null or for (node.parts) |part| {
            if (tree_zig.sees(author, part.visibility)) break true;
        } else false;
    }
};
