// SPDX-License-Identifier: MPL-2.0

//! A tree in memory: its participants, its nodes, and its chats. A node
//! does not change once it is added. The arena of the tree owns what the
//! nodes and the participants hold and the names of the chats, and frees
//! it at once. The containers themselves grow, a binding is replaced, and
//! an arena gives back nothing that was outgrown, so they take their
//! memory from the allocator of the kernel.

const std = @import("std");
const protocol = @import("protocol");

const window = @import("../context/window.zig");

const Allocator = std.mem.Allocator;
const ChatId = protocol.id.ChatId;
const DefinitionId = protocol.id.DefinitionId;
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
    /// The minutes that the local time was ahead of UTC when the tree was
    /// made. Null where the core that made it did not say.
    offset: ?i32,
    /// The number of the last event that changed the tree.
    seq: u64 = 0,
    /// What the nodes come to, as `sizeOf` counts each.
    size: usize = 0,
    participants: std.array_hash_map.Auto(ParticipantId, model.Participant) = .empty,
    nodes: std.array_hash_map.Auto(NodeId, model.Node) = .empty,
    chats: std.array_hash_map.Auto(ChatId, Chat) = .empty,

    pub const Chat = struct {
        id: ChatId,
        name: []const u8,
        head: NodeId,
        /// In the order in which the participants were first bound. The
        /// allocator of the kernel holds each.
        bindings: std.array_hash_map.Auto(ParticipantId, Owned(model.Bound)) = .empty,
        state: State = .idle,

        pub const State = union(enum) {
            idle,
            /// A generation holds the chat, which refuses every change
            /// until the generation ends.
            generating: GenerationId,
        };

        fn deinit(chat: *Chat, gpa: Allocator) void {
            for (chat.bindings.values()) |held| gpa.free(held.block);

            chat.bindings.deinit(gpa);
        }

        /// Puts a binding in the place of the one that its participant
        /// has. There is room for it.
        pub fn bind(chat: *Chat, gpa: Allocator, held: Owned(model.Bound)) void {
            if (chat.bindings.fetchPutAssumeCapacity(held.value.participant, held)) |replaced| gpa.free(replaced.value.block);
        }

        /// The chat as an operator sees it. The list of the bindings lives
        /// in `arena`, and the rest in the state.
        pub fn whole(chat: *const Chat, arena: Allocator) Allocator.Error!model.Chat {
            const bindings = try arena.alloc(model.Bound, chat.bindings.count());

            for (chat.bindings.values(), bindings) |held, *bound| bound.* = held.value;

            return .{ .id = chat.id, .name = chat.name, .head = chat.head, .bindings = bindings };
        }
    };

    /// A tree of its root alone. The kernel and the generations point at the
    /// tree, and the allocator of its arena points into it, so the tree
    /// lives on the heap and never moves.
    pub fn create(gpa: Allocator, id: TreeId, root: NodeId, created: i64, offset: ?i32) Allocator.Error!*Tree {
        const tree = try gpa.create(Tree);

        tree.* = .{ .gpa = gpa, .arena = .init(gpa), .id = id, .root = root, .offset = offset };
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

        for (tree.chats.values()) |*chat| chat.deinit(gpa);

        tree.chats.deinit(gpa);
        tree.nodes.deinit(gpa);
        tree.participants.deinit(gpa);
        tree.arena.deinit();
        gpa.destroy(tree);
    }

    /// `id` comes from the tree itself: a head or the parent of a node.
    pub fn node(tree: *const Tree, id: NodeId) model.Node {
        return tree.nodes.get(id).?;
    }

    /// The moment that the head of every request is written in. Nothing of
    /// it changes while the tree lives.
    pub fn beginning(tree: *const Tree) model.Moment {
        return .{
            .time = tree.node(tree.root).created,
            .offset = tree.offset,
            // An id ends with bits of chance.
            .seed = std.mem.readInt(u32, tree.id.bytes[12..16], .little),
        };
    }

    /// An operator sees every tree; a participant sees the tree it is in.
    pub fn admits(tree: *const Tree, role: model.Role) bool {
        return switch (role) {
            .operator => true,
            .participant => |id| tree.participants.contains(id),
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

// What a participant is told whole, and not member by member as below.
comptime {
    // Everyone in the tree: who is in it, and the parts that it sees.
    expectMembers(model.Participant, &.{ .id, .kind, .name });
    expectMembers(model.Part, &.{ .content, .visibility });

    // The author of a node: what its request took and was made with.
    expectMembers(model.Provenance.Input, &.{ .estimate, .head, .lean, .reported, .tail });
    expectMembers(model.Bound, &.{ .binding, .participant, .seq });
    expectMembers(model.Binding.Character, &.{ .budget, .card, .lorebooks, .parameters, .prompt });
    expectMembers(model.Binding.Human, &.{ .lorebooks, .persona });
}

/// Fails the build when `T` has a member beside `told`, until someone
/// decides who learns it.
fn expectMembers(comptime T: type, comptime told: []const std.meta.FieldEnum(T)) void {
    for (fields(T)) |member| {
        if (std.mem.findScalar(std.meta.FieldEnum(T), told, member) == null) {
            @compileError("a participant is told a `" ++ @typeName(T) ++ "` whole, and nobody decided so of `" ++ @tagName(member) ++ "`");
        }
    }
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
        .provenance = if (node.provenance) |made| projectProvenance(node, made, viewer) else null,
    };
}

/// What a participant learns of how a node was made. The counts of a request
/// measure what its speaker sees, hidden parts included, and where its
/// window begins depends on them, so another could take the size of what is
/// hidden from it out of either. What the speaker is bound to is no more for
/// another to know. Of a reply that goes on across other nodes it would
/// learn that the speaker saw nothing of those. What carries the calls is
/// the operator's alone.
fn projectProvenance(node: model.Node, made: model.Provenance, viewer: ParticipantId) model.Provenance {
    const spoke = viewer.eql(node.author.?);
    const follows = if (made.resumes) |reply| reply.eql(node.parent.?) else false;

    return .{
        .assembler = made.assembler,
        .resumes = if (spoke or follows) made.resumes else null,
        .first = if (spoke) made.first else null,
        .input = if (spoke) made.input else null,
        .carrier = null,
        .bindings = if (spoke) made.bindings else null,
        .moment = if (spoke) moment: {
            const moment = made.moment orelse break :moment null;

            // Where the host is, is the operator's to know as well.
            break :moment .{ .time = moment.time, .offset = null, .seed = moment.seed };
        } else null,
    };
}

/// The chat as `role` sees it. What a participant generates with is the
/// operator's to know: a card holds what its character knows and another
/// must not, and whoever knows a budget could take the size of a hidden
/// part out of an overflow.
pub fn projectChat(chat: model.Chat, role: model.Role) model.Chat {
    return .{
        .id = chat.id,
        .name = chat.name,
        .head = chat.head,
        .bindings = switch (role) {
            .operator => chat.bindings,
            .participant => null,
        },
    };
}

/// Whether `binding` can be that of a participant of `kind`. Whether its
/// versions exist only the storage knows.
pub fn soundBinding(gpa: Allocator, kind: model.Participant.Kind, binding: model.Binding) Allocator.Error!bool {
    if (binding != kind) return false;

    const lorebooks = switch (binding) {
        .human => |human| human.lorebooks,
        .character => |character| if (window.valid(character.budget)) character.lorebooks else return false,
    };

    var books: std.array_hash_map.Auto(DefinitionId, void) = .empty;
    defer books.deinit(gpa);

    try books.ensureTotalCapacity(gpa, lorebooks.len);

    // A book that is bound twice would say everything twice.
    for (lorebooks) |lorebook| {
        if (books.getOrPutAssumeCapacity(lorebook.definition).found_existing) return false;
    }

    return true;
}

/// Whether a generation of `speaker` is made with `bound`, and the speaker
/// may know it: its own binding, and that of a human.
pub fn serves(bound: model.Bound, speaker: ParticipantId) bool {
    return switch (bound.binding) {
        .human => true,
        .character => bound.participant.eql(speaker),
    };
}

/// Whether a name or the text of a part says something: characters, and at
/// least one of them.
pub fn isText(bytes: []const u8) bool {
    return bytes.len != 0 and std.unicode.utf8ValidateSlice(bytes);
}

/// Whether a node of `tree` can hold `parts`. One that says nothing and one
/// that nobody may see cannot be told from a mistake.
pub fn soundParts(tree: *const Tree, parts: []const model.Part) bool {
    for (parts) |part| {
        switch (part.content) {
            .text => |text| if (!isText(text)) return false,
        }

        switch (part.visibility) {
            .all => {},
            .only => |allowed| {
                if (allowed.len == 0) return false;

                for (allowed) |id| {
                    if (!tree.participants.contains(id)) return false;
                }
            },
        }
    }

    return parts.len != 0;
}

/// Whether the names of `carrier` are text. A log that held others could
/// not be read back.
pub fn soundCarrier(carrier: model.Carrier) bool {
    return std.unicode.utf8ValidateSlice(carrier.format) and std.unicode.utf8ValidateSlice(carrier.model);
}

/// How many versions `binding` names.
pub fn references(binding: model.Binding) usize {
    var count: usize = 0;

    switch (binding) {
        inline else => |members| inline for (@typeInfo(@TypeOf(members)).@"struct".field_names) |name| {
            const member = @field(members, name);

            switch (@TypeOf(member)) {
                ?model.Reference => count += @intFromBool(member != null),
                []const model.Reference => count += member.len,
                model.Budget => {},
                else => @compileError("nothing says whether `" ++ name ++ "` of a binding names a version"),
            }
        },
    }

    return count;
}

/// The fields of a struct, for a `switch` that one it gains does not pass.
pub fn fields(comptime T: type) []const std.meta.FieldEnum(T) {
    return std.enums.values(std.meta.FieldEnum(T));
}

/// What a node counts for in the size of its tree: the bytes of its text,
/// and those of the names and the bindings by which it says how it was made.
/// Each is bounded for one node, and here for all.
pub fn sizeOf(node: model.Node) usize {
    var size: usize = 0;

    for (node.parts) |part| {
        switch (part.content) {
            .text => |text| size += text.len,
        }
    }

    const made = node.provenance orelse return size;

    inline for (comptime fields(model.Provenance)) |field| switch (field) {
        .bindings => for (made.bindings orelse &.{}) |bound| {
            size += @sizeOf(model.Bound) + references(bound.binding) * @sizeOf(model.Reference);
        },
        .carrier => if (made.carrier) |carrier| {
            size += carrier.format.len + carrier.model.len;
        },
        // Of one size in every node.
        .assembler, .first, .input, .moment, .resumes => {},
    };

    return size;
}

/// A value of the protocol whose memory is its own.
pub fn Owned(comptime T: type) type {
    return struct {
        value: T,
        /// The one allocation that holds all the value points to.
        block: []u8,
    };
}

/// Copies what `value` points to into one allocation. A copy that is not
/// needed after all is then given back whole, because an arena takes back
/// only the allocation it made last.
pub fn own(allocator: Allocator, comptime T: type, value: T) Allocator.Error!Owned(T) {
    const block = try allocator.alloc(u8, reach(value));
    errdefer allocator.free(block);

    var carved: std.heap.FixedBufferAllocator = .init(block);

    return .{ .value = try copy(carved.allocator(), value), .block = block };
}

/// The most bytes that `copy` takes for `value`, those that align a slice
/// included.
fn reach(value: anytype) usize {
    var len: usize = 0;

    switch (@typeInfo(@TypeOf(value))) {
        .optional => if (value) |present| {
            len = reach(present);
        },
        .pointer => |info| {
            len = @alignOf(info.child) - 1 + value.len * @sizeOf(info.child);

            if (info.child != u8) {
                for (value) |element| len += reach(element);
            }
        },
        .@"struct" => |info| inline for (info.field_names) |name| {
            len += reach(@field(value, name));
        },
        .@"union" => switch (value) {
            inline else => |payload| len = reach(payload),
        },
        else => {},
    }

    return len;
}

fn copy(within: Allocator, value: anytype) Allocator.Error!@TypeOf(value) {
    const T = @TypeOf(value);

    switch (@typeInfo(T)) {
        .optional => return if (value) |present| try copy(within, present) else null,
        .pointer => |info| {
            if (info.child == u8) return within.dupe(u8, value);

            const elements = try within.alloc(info.child, value.len);

            for (value, elements) |element, *made| made.* = try copy(within, element);

            return elements;
        },
        .@"struct" => |info| {
            var made = value;

            inline for (info.field_names) |name| @field(made, name) = try copy(within, @field(value, name));

            return made;
        },
        .@"union" => switch (value) {
            inline else => |payload, tag| return @unionInit(T, @tagName(tag), try copy(within, payload)),
        },
        else => return value,
    }
}

const testing = std.testing;

test "a value is copied into one allocation, which an arena takes back" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const author: ParticipantId = .{ .bytes = @splat(1) };

    const parts: []const model.Part = &.{
        .{ .visibility = .{ .only = &.{author} }, .content = .{ .text = "a thought" } },
        .{ .visibility = .all, .content = .{ .text = "Hello." } },
    };

    const first = try own(arena.allocator(), []const model.Part, parts);

    try testing.expectEqualDeep(parts, first.value);

    // The copy shares nothing with its source.
    try testing.expect(first.value.ptr != parts.ptr);
    try testing.expect(first.value[0].visibility.only.ptr != parts[0].visibility.only.ptr);
    try testing.expect(first.value[0].content.text.ptr != parts[0].content.text.ptr);

    arena.allocator().free(first.block);

    // The next copy lies where the one given back lay.
    const second = try own(arena.allocator(), []const model.Part, parts);

    try testing.expectEqual(first.block.ptr, second.block.ptr);
}

test "a copy finds room for lists that lie behind bytes, wherever its memory begins" {
    const reference: model.Reference = .{ .definition = .{ .bytes = @splat(2) }, .version = .{ .bytes = @splat(3) } };
    const budget: model.Budget = .{ .window = 8, .reserve = 1 };

    const chat: model.Chat = .{
        .id = .{ .bytes = @splat(1) },
        .name = "a name of no even length",
        .head = .{ .bytes = @splat(1) },
        .bindings = &.{
            .{ .participant = .{ .bytes = @splat(4) }, .seq = 3, .binding = .{ .character = .{
                .card = reference,
                .lorebooks = &.{ reference, reference, reference },
                .budget = budget,
            } } },
            .{ .participant = .{ .bytes = @splat(5) }, .seq = 7, .binding = .{ .human = .{ .lorebooks = &.{reference} } } },
        },
    };

    // An allocation of bytes may begin at any address.
    for (0..@alignOf(model.Bound)) |offset| {
        var memory: [1024]u8 align(@alignOf(model.Bound)) = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(memory[offset..]);

        const owned = try own(fixed.allocator(), model.Chat, chat);

        try testing.expectEqualDeep(chat, owned.value);
    }
}

test "a binding is of the kind of its participant, has room for a history, and names a book once" {
    const book: model.Reference = .{ .definition = .{ .bytes = @splat(2) }, .version = .{ .bytes = @splat(3) } };
    const later: model.Reference = .{ .definition = book.definition, .version = .{ .bytes = @splat(4) } };
    const other: model.Reference = .{ .definition = .{ .bytes = @splat(5) }, .version = book.version };
    const budget: model.Budget = .{ .window = 8, .reserve = 1 };

    const cases = [_]struct { bool, model.Participant.Kind, model.Binding }{
        .{ true, .human, .{ .human = .{} } },
        .{ true, .human, .{ .human = .{ .persona = book, .lorebooks = &.{ book, other } } } },
        .{ false, .human, .{ .human = .{ .lorebooks = &.{ book, other, later } } } },
        .{ false, .human, .{ .character = .{ .budget = budget } } },
        .{ true, .character, .{ .character = .{ .budget = budget } } },
        .{ false, .character, .{ .character = .{ .budget = .{ .window = 8, .reserve = 8 } } } },
        .{ false, .character, .{ .character = .{ .lorebooks = &.{ book, book }, .budget = budget } } },
        .{ false, .character, .{ .human = .{} } },
    };

    for (cases, 0..) |case, index| {
        errdefer std.debug.print("case {d}\n", .{index});

        const expected, const kind, const binding = case;

        try testing.expectEqual(expected, try soundBinding(testing.allocator, kind, binding));
    }
}

/// Expects that no member has the value it would have if it were left out,
/// since a test that compares what is told could not tell the two apart.
fn expectSaid(value: anytype) !void {
    const info = @typeInfo(@TypeOf(value)).@"struct";

    inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
        const default = attrs.defaultValue(Field) orelse continue;

        errdefer std.debug.print("`{s}` is left out\n", .{name});

        try testing.expect(!std.meta.eql(default, @field(value, name)));
    }
}

test "what is hidden in a node and what its provenance tells reach its author and an operator alone" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const author: ParticipantId = .{ .bytes = @splat(1) };
    const other: ParticipantId = .{ .bytes = @splat(2) };
    const first: NodeId = .{ .bytes = @splat(8) };
    const other_node: NodeId = .{ .bytes = @splat(7) };
    const bindings: []const model.Bound = &.{.{ .participant = other, .seq = 3, .binding = .{ .human = .{} } }};

    const node: model.Node = .{
        .id = .{ .bytes = @splat(9) },
        .parent = first,
        .author = author,
        .parts = &.{
            .{ .visibility = .{ .only = &.{author} }, .content = .{ .text = "a thought" } },
            .{ .visibility = .all, .content = .{ .text = "Hello." } },
        },
        .created = 7,
        .origin = .{ .copy_of = first },
        .incomplete = true,
        .provenance = .{
            .assembler = 1,
            .resumes = other_node,
            .first = first,
            .input = .{ .estimate = 40, .reported = 44 },
            .carrier = .{ .format = "bytes", .model = "a-model" },
            .bindings = bindings,
            .moment = .{ .time = 5, .offset = 120, .seed = 6 },
        },
    };

    const for_operator = try project(arena.allocator(), node, .operator);
    const for_author = try project(arena.allocator(), node, .{ .participant = author });
    const for_other = try project(arena.allocator(), node, .{ .participant = other });

    try expectSaid(node);
    try expectSaid(node.provenance.?);

    // Every other member is the same for all.
    var spoken = node;
    var withheld = node;

    spoken.provenance.?.carrier = null;
    spoken.provenance.?.moment.?.offset = null;
    withheld.parts = node.parts[1..];
    withheld.provenance = .{ .assembler = 1, .first = null, .input = null };

    try testing.expectEqualDeep(node, for_operator);
    try testing.expectEqualDeep(spoken, for_author);
    try testing.expectEqualDeep(withheld, for_other);

    // Everyone finds the parent of a node by itself, and may know that the
    // node goes on in it.
    var following = node;

    following.provenance.?.resumes = first;

    try testing.expectEqual(first, (try project(arena.allocator(), following, .{ .participant = other })).provenance.?.resumes);
}

test "a node counts for its text and for what it says of how it was made" {
    const book: model.Reference = .{ .definition = .{ .bytes = @splat(2) }, .version = .{ .bytes = @splat(3) } };

    var node: model.Node = .{
        .id = .{ .bytes = @splat(9) },
        .parent = .{ .bytes = @splat(8) },
        .author = .{ .bytes = @splat(1) },
        .parts = &.{
            .{ .visibility = .all, .content = .{ .text = "Hello." } },
            .{ .visibility = .all, .content = .{ .text = "Bo?" } },
        },
        .created = 7,
        .origin = .plain,
        .incomplete = false,
    };

    try testing.expectEqual(9, sizeOf(node));

    node.provenance = .{ .assembler = 1, .first = null, .input = null };

    try testing.expectEqual(9, sizeOf(node));

    node.provenance.?.carrier = .{ .format = "bytes", .model = "a-model" };
    node.provenance.?.bindings = &.{
        .{ .participant = .{ .bytes = @splat(1) }, .seq = 3, .binding = .{ .character = .{
            .card = book,
            .lorebooks = &.{ book, book },
            .budget = .{ .window = 8, .reserve = 1 },
        } } },
        .{ .participant = .{ .bytes = @splat(2) }, .seq = 4, .binding = .{ .human = .{ .persona = book } } },
    };

    // The text, the two names, the two bindings, and the four versions that
    // these name.
    try testing.expectEqual(9 + 12 + 2 * @sizeOf(model.Bound) + 4 * @sizeOf(model.Reference), sizeOf(node));
}
