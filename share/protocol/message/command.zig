// SPDX-License-Identifier: MIT

//! Commands and their replies. A command is the only way a client reads or
//! changes the state of the core; a read is a command that does not mutate.

const id = @import("../id.zig");
const model = @import("../model.zig");

pub const Name = enum {
    hello,
    @"tree.create",
    @"tree.read",
    @"chat.read",
    @"chat.move",
    @"node.append",
    @"generation.start",
    @"generation.cancel",
};

pub const Command = union(Name) {
    hello: Hello,
    @"tree.create": TreeCreate,
    @"tree.read": TreeRead,
    @"chat.read": ChatRead,
    @"chat.move": ChatMove,
    @"node.append": NodeAppend,
    @"generation.start": GenerationStart,
    @"generation.cancel": GenerationCancel,

    /// Opens a connection: settles the version of the protocol. A client
    /// does not choose its role; the reply tells the one it was given.
    pub const Hello = struct {
        /// The versions of the protocol the client speaks.
        versions: []const u32,
    };

    pub const TreeCreate = struct {
        participants: []const NewParticipant,
        /// The name of the first chat, whose head is the root.
        chat: []const u8,

        pub const NewParticipant = struct {
            kind: model.Participant.Kind,
            name: []const u8,
        };
    };

    pub const TreeRead = struct {
        tree: id.TreeId,
    };

    /// Reads the path from the head toward the root.
    pub const ChatRead = struct {
        chat: id.ChatId,
        /// The most nodes to return.
        limit: u32,
    };

    pub const ChatMove = struct {
        chat: id.ChatId,
        /// The head the client believes the chat has.
        expect: id.NodeId,
        to: id.NodeId,
    };

    pub const NodeAppend = struct {
        chat: id.ChatId,
        /// The head the client believes the chat has.
        expect: id.NodeId,
        author: id.ParticipantId,
        parts: []const model.Part,
    };

    pub const GenerationStart = struct {
        chat: id.ChatId,
        /// The head the client believes the chat has.
        expect: id.NodeId,
        /// The participant that speaks.
        as: id.ParticipantId,
        /// How much of the history the request may hold.
        budget: model.Budget,
    };

    pub const GenerationCancel = struct {
        generation: id.GenerationId,
    };
};

/// What an accepted command returns. It names what the command created; a
/// client builds its view from events.
pub const Reply = union(Name) {
    hello: Hello,
    @"tree.create": TreeCreate,
    @"tree.read": TreeRead,
    @"chat.read": ChatRead,
    @"chat.move": Empty,
    @"node.append": NodeAppend,
    @"generation.start": GenerationStart,
    @"generation.cancel": Empty,

    pub const Empty = struct {};

    pub const Hello = struct {
        version: u32,
        role: model.Role,
    };

    pub const TreeCreate = struct {
        tree: id.TreeId,
        root: id.NodeId,
        chat: id.ChatId,
        /// In the order the command listed them.
        participants: []const id.ParticipantId,
    };

    pub const TreeRead = struct {
        participants: []const model.Participant,
        chats: []const model.Chat,
    };

    pub const ChatRead = struct {
        /// From the head toward the root, projected for the caller.
        nodes: []const model.Node,
    };

    pub const NodeAppend = struct {
        node: id.NodeId,
    };

    pub const GenerationStart = struct {
        generation: id.GenerationId,
    };
};
