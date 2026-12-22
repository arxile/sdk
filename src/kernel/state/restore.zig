// SPDX-License-Identifier: MPL-2.0

//! The way back of a tree from the records of its steps. The records come
//! from a file that anyone may have changed, so each is checked before it
//! is applied, and the tree joins the state when all of them held. The
//! limits of the host are not asked: a tree that was within them when it
//! was written opens under tighter ones, and only takes no more.

const std = @import("std");
const protocol = @import("protocol");

const Kernel = @import("../kernel.zig").Kernel;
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
    /// The participants of the tree, and where each of its chats lies. The
    /// tree looks through its lists, which the host keeps short and a file
    /// need not.
    participants: std.array_hash_map.Auto(ParticipantId, void) = .empty,
    chats: std.array_hash_map.Auto(ChatId, usize) = .empty,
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
        const gpa = restore.kernel.gpa;

        if (restore.tree) |tree| tree.destroy();

        restore.chats.deinit(gpa);
        restore.participants.deinit(gpa);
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
                .@"chat.created" => |data| try restore.addChat(tree, data.chat),
                .@"chat.moved" => |data| try restore.moveChat(tree, data.chat, data.head),
                .@"node.added" => |data| try restore.addNode(tree, data.node),
                .@"tree.created",
                .@"generation.started",
                .@"generation.delta",
                .@"generation.finished",
                .@"generation.canceled",
                .@"generation.failed",
                => return error.Damaged,
            }

            tree.seq = record.seq;
        }
    }

    /// Takes the end of the records and checks what only the whole tree
    /// can tell.
    pub fn complete(restore: *Restore) error{Damaged}!void {
        if (restore.chats.count() == 0) return error.Damaged;

        // An id belongs to one tree. A file that was copied by hand and
        // given another name would bring the same ones twice.
        for (restore.chats.keys()) |id| {
            if (restore.kernel.chats.contains(id)) return error.Damaged;
        }

        for (restore.participants.keys()) |id| {
            if (restore.kernel.participants.contains(id)) return error.Damaged;
        }

        restore.completed = true;
    }

    /// Puts a completed tree into the state of the kernel, which was not
    /// stepped since the start. When it fails, the state is as it was.
    pub fn commit(restore: *Restore) Allocator.Error!void {
        std.debug.assert(restore.completed);

        const kernel = restore.kernel;
        const gpa = kernel.gpa;
        const tree = restore.tree.?;

        try kernel.trees.ensureUnusedCapacity(gpa, 1);
        try kernel.chats.ensureUnusedCapacity(gpa, restore.chats.count());
        try kernel.participants.ensureUnusedCapacity(gpa, restore.participants.count());

        kernel.trees.putAssumeCapacityNoClobber(tree.id, tree);

        for (restore.chats.keys()) |id| kernel.chats.putAssumeCapacityNoClobber(id, tree);
        for (restore.participants.keys()) |id| kernel.participants.putAssumeCapacityNoClobber(id, tree);

        restore.tree = null;
    }

    fn create(restore: *Restore, data: Body.TreeCreated) Error!void {
        const gpa = restore.kernel.gpa;
        const root = data.root;

        const bare = root.parent == null and root.author == null and root.parts.len == 0 and
            root.origin == .plain and !root.incomplete and root.provenance == null;

        if (!bare or data.participants.len == 0) return error.Damaged;

        const tree: *Tree = try .create(gpa, restore.id, root.id);

        restore.tree = tree;

        const owned = tree.arena.allocator();

        try tree.participants.ensureTotalCapacity(gpa, data.participants.len);
        try restore.participants.ensureTotalCapacity(gpa, data.participants.len);

        for (data.participants) |participant| {
            if (!isText(participant.name) or restore.participants.contains(participant.id)) return error.Damaged;

            restore.participants.putAssumeCapacityNoClobber(participant.id, {});

            tree.participants.appendAssumeCapacity(.{
                .id = participant.id,
                .kind = participant.kind,
                .name = try owned.dupe(u8, participant.name),
            });
        }

        try tree.nodes.put(gpa, root.id, .{
            .id = root.id,
            .parent = null,
            .author = null,
            .parts = &.{},
            .created = root.created,
            .origin = .plain,
            .incomplete = false,
        });

        tree.seq = 1;
    }

    fn addChat(restore: *Restore, tree: *Tree, chat: model.Chat) Error!void {
        if (!isText(chat.name) or restore.chats.contains(chat.id)) return error.Damaged;
        if (!tree.nodes.contains(chat.head)) return error.Damaged;

        const name = try tree.arena.allocator().dupe(u8, chat.name);

        try restore.chats.put(tree.gpa, chat.id, tree.chats.items.len);
        try tree.chats.append(tree.gpa, .{ .chat = .{ .id = chat.id, .name = name, .head = chat.head } });
    }

    fn moveChat(restore: *const Restore, tree: *Tree, id: ChatId, head: NodeId) error{Damaged}!void {
        const at = restore.chats.get(id) orelse return error.Damaged;

        if (!tree.nodes.contains(head)) return error.Damaged;

        tree.chats.items[at].chat.head = head;
    }

    fn addNode(restore: *const Restore, tree: *Tree, node: model.Node) Error!void {
        if (!restore.sound(tree, node)) return error.Damaged;

        const copy = try tree_zig.copyParts(tree.arena.allocator(), node.parts);

        try tree.nodes.put(tree.gpa, node.id, .{
            .id = node.id,
            .parent = node.parent,
            .author = node.author,
            .parts = copy.parts,
            .created = node.created,
            .origin = node.origin,
            .incomplete = node.incomplete,
            .provenance = node.provenance,
        });

        tree.size += copy.size;
    }

    /// Whether `node` may join the tree: it is new, all it names is there,
    /// and it holds what the kernel relies on in a node of its own.
    fn sound(restore: *const Restore, tree: *const Tree, node: model.Node) bool {
        const parent = node.parent orelse return false;
        const author = node.author orelse return false;

        if (tree.nodes.contains(node.id) or !tree.nodes.contains(parent)) return false;
        if (!restore.participants.contains(author) or node.parts.len == 0) return false;

        var seen = false;

        for (node.parts) |part| {
            switch (part.content) {
                .text => |text| if (!isText(text)) return false,
            }

            switch (part.visibility) {
                .all => {},
                .only => |allowed| {
                    if (allowed.len == 0) return false;

                    for (allowed) |id| {
                        if (!restore.participants.contains(id)) return false;
                    }
                },
            }

            seen = seen or tree_zig.sees(author, part.visibility);
        }

        switch (node.origin) {
            .plain => {},
            .copy_of, .edit_of => |source| if (!tree.nodes.contains(source)) return false,
        }

        const made = node.provenance orelse return true;

        if (made.first) |first| {
            if (!tree.nodes.contains(first)) return false;
        }

        // The assembly of a request counts on a generated node being seen
        // by the participant that spoke it.
        return seen;
    }
};

/// A name and the text of a part hold characters, at least one.
fn isText(bytes: []const u8) bool {
    return bytes.len != 0 and std.unicode.utf8ValidateSlice(bytes);
}
