// SPDX-License-Identifier: MPL-2.0

//! A tree in memory: its participants, its nodes, and its chats. A node
//! does not change once it is added. The arena of the tree owns what the
//! nodes, the participants, and the chats hold, and frees it at once. The
//! containers themselves grow, and an arena gives back nothing that was
//! outgrown, so they take their memory from the allocator of the kernel.

const std = @import("std");
const protocol = @import("protocol");

const Allocator = std.mem.Allocator;
const ChatId = protocol.id.ChatId;
const GenerationId = protocol.id.GenerationId;
const NodeId = protocol.id.NodeId;
const ParticipantId = protocol.id.ParticipantId;
const TreeId = protocol.id.TreeId;
const model = protocol.model;

pub const Tree = struct {
    /// For the containers.
    gpa: Allocator,
    /// For what the containers' elements point to.
    arena: std.heap.ArenaAllocator,
    id: TreeId,
    root: NodeId,
    /// The number of the last event that changed the tree.
    seq: u64 = 0,
    /// The bytes of text in the nodes.
    size: usize = 0,
    participants: std.ArrayList(model.Participant) = .empty,
    nodes: std.array_hash_map.Auto(NodeId, model.Node) = .empty,
    chats: std.ArrayList(Chat) = .empty,

    pub const Chat = struct {
        chat: model.Chat,
        state: State = .idle,

        pub const State = union(enum) {
            idle,
            /// A generation holds the chat, which refuses every change
            /// until the generation ends.
            generating: GenerationId,
        };
    };

    /// A tree of its root alone. The kernel and the generations point at the
    /// tree, and the allocator of its arena points into it, so the tree
    /// lives on the heap and never moves.
    pub fn create(gpa: Allocator, id: TreeId, root: NodeId, created: i64) Allocator.Error!*Tree {
        const tree = try gpa.create(Tree);

        tree.* = .{ .gpa = gpa, .arena = .init(gpa), .id = id, .root = root };
        errdefer tree.destroy();

        try tree.nodes.put(gpa, root, .{
            .id = root,
            .parent = null,
            .author = null,
            .parts = &.{},
            .created = created,
            .origin = .plain,
            .incomplete = false,
        });

        return tree;
    }

    pub fn destroy(tree: *Tree) void {
        const gpa = tree.gpa;

        tree.chats.deinit(gpa);
        tree.nodes.deinit(gpa);
        tree.participants.deinit(gpa);
        tree.arena.deinit();
        gpa.destroy(tree);
    }

    pub fn participant(tree: *const Tree, id: ParticipantId) ?model.Participant {
        for (tree.participants.items) |candidate| {
            if (candidate.id.eql(id)) return candidate;
        }

        return null;
    }

    /// `id` comes from the tree itself: a head or the parent of a node.
    pub fn node(tree: *const Tree, id: NodeId) model.Node {
        return tree.nodes.get(id).?;
    }

    pub fn chat(tree: *Tree, id: ChatId) ?*Chat {
        for (tree.chats.items) |*candidate| {
            if (candidate.chat.id.eql(id)) return candidate;
        }

        return null;
    }

    /// An operator sees every tree; a participant sees the tree it is in.
    pub fn admits(tree: *const Tree, role: model.Role) bool {
        return switch (role) {
            .operator => true,
            .participant => |id| tree.participant(id) != null,
        };
    }
};

pub fn sees(viewer: ParticipantId, visibility: model.Visibility) bool {
    return switch (visibility) {
        .all => true,
        .only => |allowed| for (allowed) |id| {
            if (id.eql(viewer)) break true;
        } else false,
    };
}

/// The node as `role` sees it. The result shares memory with `node`. A
/// node keeps its place in the tree even when the receiver sees none of
/// its parts, because the path runs through it.
pub fn project(arena: Allocator, node: model.Node, role: model.Role) Allocator.Error!model.Node {
    const viewer = switch (role) {
        .operator => return node,
        .participant => |id| id,
    };

    var visible: std.ArrayList(model.Part) = .empty;

    for (node.parts) |part| {
        if (sees(viewer, part.visibility)) try visible.append(arena, part);
    }

    // The counts of a request measure what its speaker sees, hidden parts
    // included, and where its window begins depends on them, so another
    // participant could take the size of what is hidden from it out of
    // either.
    const provenance: ?model.Provenance = if (node.provenance) |made|
        if (viewer.eql(node.author.?)) made else .{ .assembler = made.assembler, .first = null, .input = null }
    else
        null;

    // Named field by field and not copied whole: a field that a node gains
    // does not compile here, or is withheld when it has a default, until
    // someone decides that a participant may see it.
    return .{
        .id = node.id,
        .parent = node.parent,
        .author = node.author,
        .parts = visible.items,
        .created = node.created,
        .origin = node.origin,
        .incomplete = node.incomplete,
        .provenance = provenance,
    };
}

/// The parts of a node in memory that a tree owns.
pub const Copy = struct {
    parts: []const model.Part,
    /// The bytes of text in the parts.
    size: usize,
    /// The one allocation the parts and all they point to lie in.
    block: []u8,
};

/// Copies the parts and everything they point to into one allocation. A
/// node that never joins its tree is then given back whole, because an
/// arena takes back only the allocation it made last.
pub fn copyParts(owned: Allocator, parts: []const model.Part) Allocator.Error!Copy {
    // The array of the parts lies first and may need padding to its
    // alignment. What follows it is bytes and needs none.
    comptime std.debug.assert(@alignOf(ParticipantId) == 1);

    var len: usize = @alignOf(model.Part) - 1 + parts.len * @sizeOf(model.Part);
    var size: usize = 0;

    for (parts) |part| {
        switch (part.visibility) {
            .all => {},
            .only => |allowed| len += allowed.len * @sizeOf(ParticipantId),
        }

        switch (part.content) {
            .text => |text| {
                len += text.len;
                size += text.len;
            },
        }
    }

    const block = try owned.alloc(u8, len);
    errdefer owned.free(block);

    var carved: std.heap.FixedBufferAllocator = .init(block);

    const within = carved.allocator();
    const copies = try within.alloc(model.Part, parts.len);

    for (parts, copies) |part, *copy| {
        copy.* = .{
            .visibility = switch (part.visibility) {
                .all => .all,
                .only => |allowed| .{ .only = try within.dupe(ParticipantId, allowed) },
            },
            .content = switch (part.content) {
                .text => |text| .{ .text = try within.dupe(u8, text) },
            },
        };
    }

    return .{ .parts = copies, .size = size, .block = block };
}

const testing = std.testing;

test "the parts of a node are copied into one allocation, which an arena takes back" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const author: ParticipantId = .{ .bytes = @splat(1) };

    const parts = [_]model.Part{
        .{ .visibility = .{ .only = &.{author} }, .content = .{ .text = "a thought" } },
        .{ .visibility = .all, .content = .{ .text = "Hello." } },
    };

    const first = try copyParts(arena.allocator(), &parts);

    try testing.expectEqual(15, first.size);
    try testing.expectEqualStrings("a thought", first.parts[0].content.text);
    try testing.expectEqual(author, first.parts[0].visibility.only[0]);
    try testing.expectEqualStrings("Hello.", first.parts[1].content.text);

    // The copy shares nothing with its source.
    try testing.expect(first.parts[0].content.text.ptr != parts[0].content.text.ptr);

    arena.allocator().free(first.block);

    // The next copy lies where the one given back lay.
    const second = try copyParts(arena.allocator(), &parts);

    try testing.expectEqual(first.block.ptr, second.block.ptr);
}

test "a participant sees the open parts and the parts that name it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const author: ParticipantId = .{ .bytes = @splat(1) };
    const other: ParticipantId = .{ .bytes = @splat(2) };

    const node: model.Node = .{
        .id = .{ .bytes = @splat(9) },
        .parent = null,
        .author = author,
        .parts = &.{
            .{ .visibility = .{ .only = &.{author} }, .content = .{ .text = "a thought" } },
            .{ .visibility = .all, .content = .{ .text = "Hello." } },
        },
        .created = 0,
        .origin = .plain,
        .incomplete = false,
    };

    const for_operator = try project(arena.allocator(), node, .operator);
    const for_author = try project(arena.allocator(), node, .{ .participant = author });
    const for_other = try project(arena.allocator(), node, .{ .participant = other });

    try testing.expectEqual(2, for_operator.parts.len);
    try testing.expectEqual(2, for_author.parts.len);
    try testing.expectEqual(1, for_other.parts.len);
    try testing.expectEqualStrings("Hello.", for_other.parts[0].content.text);
}

test "what a provenance tells of its request reaches its author and an operator alone" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const author: ParticipantId = .{ .bytes = @splat(1) };
    const other: ParticipantId = .{ .bytes = @splat(2) };
    const first: NodeId = .{ .bytes = @splat(8) };

    const node: model.Node = .{
        .id = .{ .bytes = @splat(9) },
        .parent = first,
        .author = author,
        .parts = &.{.{ .visibility = .all, .content = .{ .text = "Hello." } }},
        .created = 7,
        .origin = .{ .copy_of = first },
        .incomplete = true,
        .provenance = .{ .assembler = 1, .first = first, .input = .{ .estimate = 40, .reported = 44 } },
    };

    const for_operator = try project(arena.allocator(), node, .operator);
    const for_author = try project(arena.allocator(), node, .{ .participant = author });
    const for_other = try project(arena.allocator(), node, .{ .participant = other });

    // Every other member is the same for all, and none here has the value
    // that a member left out would have.
    var withheld = node;

    withheld.provenance = .{ .assembler = 1, .first = null, .input = null };

    try testing.expectEqualDeep(node, for_operator);
    try testing.expectEqualDeep(node, for_author);
    try testing.expectEqualDeep(withheld, for_other);
}
