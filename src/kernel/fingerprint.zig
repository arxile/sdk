// SPDX-License-Identifier: MPL-2.0

//! A hash of the whole state of a kernel, by which a test tells that a
//! step changed nothing. Each type of the state is hashed by a `switch` over
//! its fields, so a field it gains does not compile until someone says how
//! it is hashed, or that it holds no state.

const std = @import("std");

const Definition = @import("state/definition.zig").Definition;
const Generation = @import("state/generation.zig").Generation;
const Kernel = @import("kernel.zig").Kernel;
const Tree = @import("state/tree.zig").Tree;

const Wyhash = std.hash.Wyhash;

pub fn fingerprint(kernel: *const Kernel) u64 {
    var hasher: Wyhash = .init(0);

    inline for (comptime fields(Kernel)) |field| switch (field) {
        // The one holds memory, and the other is set once.
        .gpa, .limits => {},
        .connections => {
            mix(&hasher, kernel.connections.keys());
            mix(&hasher, kernel.connections.values());
        },
        .trees => for (kernel.trees.values()) |tree| mixTree(&hasher, tree),
        // A tree is hashed above, and here it is only named.
        .chats, .participants => {
            const lies = @field(kernel, @tagName(field));

            mix(&hasher, lies.keys());

            for (lies.values()) |tree| mix(&hasher, tree.id);
        },
        .generations => for (kernel.generations.values()) |running| mixGeneration(&hasher, running),
        .definitions => {
            mix(&hasher, kernel.definitions.keys());

            for (kernel.definitions.values()) |definition| mixDefinition(&hasher, definition);
        },
    };

    return hasher.final();
}

fn mixTree(hasher: *Wyhash, tree: *const Tree) void {
    inline for (comptime fields(Tree)) |field| switch (field) {
        .gpa, .arena => {},
        .id, .root, .offset, .seq, .size => mix(hasher, @field(tree, @tagName(field))),
        // Each value holds its key.
        .participants, .nodes => mix(hasher, @field(tree, @tagName(field)).values()),
        .chats => for (tree.chats.values()) |chat| mixChat(hasher, chat),
    };
}

fn mixChat(hasher: *Wyhash, chat: Tree.Chat) void {
    inline for (comptime fields(Tree.Chat)) |field| switch (field) {
        .id, .name, .head, .state => mix(hasher, @field(chat, @tagName(field))),
        // Each names its participant. The rest is the memory it lies in.
        .bindings => for (chat.bindings.values()) |held| mix(hasher, held.value),
    };
}

fn mixGeneration(hasher: *Wyhash, running: *const Generation) void {
    inline for (comptime fields(Generation)) |field| switch (field) {
        .tree => mix(hasher, running.tree.id),
        .id, .chat, .speaker, .carrier, .resumes, .first, .input, .moment, .size => mix(hasher, @field(running, @tagName(field))),
        .parts => for (running.parts.items) |part| {
            inline for (comptime fields(Generation.Building)) |member| switch (member) {
                .hidden => mix(hasher, part.hidden),
                .text => mix(hasher, part.text.items),
            };
        },
    };
}

fn mixDefinition(hasher: *Wyhash, definition: Definition) void {
    inline for (comptime fields(Definition)) |field| switch (field) {
        .kind => mix(hasher, definition.kind),
        .versions => mix(hasher, definition.versions.keys()),
    };
}

fn fields(comptime T: type) []const std.meta.FieldEnum(T) {
    return std.enums.values(std.meta.FieldEnum(T));
}

/// Hashes a value through every slice and union in it, each slice with its
/// length, so that two texts never hash as one.
fn mix(hasher: *Wyhash, value: anytype) void {
    std.hash.autoHashStrat(hasher, value, .DeepRecursive);
}
