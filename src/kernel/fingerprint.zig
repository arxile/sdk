// SPDX-License-Identifier: MPL-2.0

//! A hash of the whole state of a kernel, by which a test tells that a
//! step changed nothing. It reads every field that holds state. The lists
//! below name the fields it was written for, and the build fails when a
//! type gains or loses one, until the hash and the list take the change.

const std = @import("std");

const Definition = @import("state/definition.zig").Definition;
const Generation = @import("state/generation.zig").Generation;
const Tree = @import("state/tree.zig").Tree;
const VersionId = @import("protocol").id.VersionId;
const kernel_zig = @import("kernel.zig");

const Kernel = kernel_zig.Kernel;

comptime {
    // The allocators, the arena, the limits, and the measure are no state:
    // the first three hold memory, and the last two are set once.
    expectFields(Kernel, &.{ "gpa", "limits", "measure", "connections", "trees", "chats", "participants", "generations", "definitions" });
    expectFields(Definition, &.{ "kind", "versions" });
    expectFields(kernel_zig.Connection, &.{ "role", "stage" });
    expectFields(Tree, &.{ "gpa", "arena", "id", "root", "seq", "size", "participants", "nodes", "chats" });
    expectFields(Tree.Chat, &.{ "chat", "state" });
    expectFields(Generation, &.{ "id", "tree", "chat", "speaker", "provenance", "parts", "size" });
    expectFields(Generation.Building, &.{ "hidden", "text" });
}

fn expectFields(comptime T: type, comptime expected: []const []const u8) void {
    const actual = @typeInfo(T).@"struct".field_names;
    const changed = "the fields of " ++ @typeName(T) ++ " changed, and the fingerprint must take the change";

    if (actual.len != expected.len) @compileError(changed);

    for (actual, expected) |name, known| {
        if (!std.mem.eql(u8, name, known)) @compileError(changed ++ ": '" ++ name ++ "'");
    }
}

pub fn fingerprint(kernel: *const Kernel) u64 {
    var hasher: std.hash.Wyhash = .init(0);

    for (kernel.connections.keys(), kernel.connections.values()) |connection, state| {
        mix(&hasher, @backingInt(connection));
        mix(&hasher, @backingInt(state.stage));
        mixDeep(&hasher, state.role);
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
        mixDeep(&hasher, running.provenance);
        mix(&hasher, running.size);

        for (running.parts.items) |part| {
            mix(&hasher, part.hidden);
            mixText(&hasher, part.text.items);
        }
    }

    for (kernel.definitions.keys(), kernel.definitions.values()) |id, definition| {
        hasher.update(&id.bytes);
        mix(&hasher, @backingInt(definition.kind));
        mixDeep(&hasher, @as([]const VersionId, definition.versions.items));
    }

    return hasher.final();
}

fn mix(hasher: *std.hash.Wyhash, value: anytype) void {
    hasher.update(std.mem.asBytes(&value));
}

/// The length goes first, so that two texts never hash as one.
fn mixText(hasher: *std.hash.Wyhash, text: []const u8) void {
    mix(hasher, text.len);
    hasher.update(text);
}

/// Hashes a value of the protocol through every slice and union in it, so
/// that a field added to one later enters the fingerprint by itself.
fn mixDeep(hasher: *std.hash.Wyhash, value: anytype) void {
    std.hash.autoHashStrat(hasher, value, .DeepRecursive);
}

fn mixTree(hasher: *std.hash.Wyhash, tree: *const Tree) void {
    hasher.update(&tree.id.bytes);
    hasher.update(&tree.root.bytes);
    mix(hasher, tree.seq);
    mix(hasher, tree.size);

    for (tree.participants.items) |participant| mixDeep(hasher, participant);

    for (tree.chats.items) |chat| {
        mixDeep(hasher, chat.chat);
        mixDeep(hasher, chat.state);
    }

    for (tree.nodes.values()) |node| mixDeep(hasher, node);
}
