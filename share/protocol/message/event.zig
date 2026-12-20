// SPDX-License-Identifier: MIT

//! Events. Every change of state produces them, and a client builds its
//! view from them.

const id = @import("../id.zig");
const model = @import("../model.zig");

pub const Name = enum {
    @"tree.created",
    @"chat.created",
    @"chat.moved",
    @"node.added",
    @"generation.started",
    @"generation.delta",
    @"generation.finished",
    @"generation.canceled",
    @"generation.failed",
};

pub const Event = struct {
    tree: id.TreeId,
    /// Counts the events of the tree from one. A client that sees a gap
    /// reads the state again.
    seq: u64,
    body: Body,
};

pub const Body = union(Name) {
    @"tree.created": TreeCreated,
    @"chat.created": ChatCreated,
    @"chat.moved": ChatMoved,
    @"node.added": NodeAdded,
    @"generation.started": GenerationStarted,
    @"generation.delta": GenerationDelta,
    @"generation.finished": GenerationFinished,
    @"generation.canceled": GenerationStopped,
    @"generation.failed": GenerationFailed,

    pub const TreeCreated = struct {
        participants: []const model.Participant,
        root: model.Node,
    };

    pub const ChatCreated = struct {
        chat: model.Chat,
    };

    pub const ChatMoved = struct {
        chat: id.ChatId,
        head: id.NodeId,
    };

    pub const NodeAdded = struct {
        /// Its parts are projected for the receiver.
        node: model.Node,
    };

    pub const GenerationStarted = struct {
        generation: id.GenerationId,
        chat: id.ChatId,
        as: id.ParticipantId,
    };

    pub const GenerationDelta = struct {
        generation: id.GenerationId,
        /// The index of the part in the node being generated.
        part: u32,
        visibility: model.Visibility,
        /// The text added to the part.
        text: []const u8,
    };

    pub const GenerationFinished = struct {
        generation: id.GenerationId,
        node: id.NodeId,
    };

    pub const GenerationStopped = struct {
        generation: id.GenerationId,
        /// The node that keeps the text received so far; null when none arrived.
        node: ?id.NodeId,
    };

    pub const GenerationFailed = struct {
        generation: id.GenerationId,
        category: Category,
        /// The node that keeps the text received so far; null when none arrived.
        node: ?id.NodeId,

        /// Why a generation failed, in terms that do not depend on the provider.
        pub const Category = enum {
            auth,
            rate_limited,
            refused,
            context_overflow,
            unavailable,
            invalid_request,
        };
    };
};
