// SPDX-License-Identifier: MIT

//! Events. Every change of state produces them, and a client builds its
//! view from them.

const id = @import("../id.zig");
const model = @import("../model.zig");

pub const Name = enum {
    @"tree.created",
    @"chat.created",
    @"chat.moved",
    @"chat.bound",
    @"node.added",
    @"generation.started",
    @"generation.delta",
    @"generation.finished",
    @"generation.canceled",
    @"generation.failed",
};

pub const Event = struct {
    tree: id.TreeId,
    /// Counts the events that change the tree, from one. An event that
    /// only tells the course of a generation carries the number of the
    /// last change before it. A client that sees a gap between two changes
    /// reads the state again.
    seq: u64,
    body: Body,
};

pub const Body = union(Name) {
    @"tree.created": TreeCreated,
    @"chat.created": ChatCreated,
    @"chat.moved": ChatMoved,
    @"chat.bound": ChatBound,
    @"node.added": NodeAdded,
    @"generation.started": GenerationStarted,
    @"generation.delta": GenerationDelta,
    @"generation.finished": GenerationFinished,
    @"generation.canceled": GenerationCanceled,
    @"generation.failed": GenerationFailed,

    pub const TreeCreated = struct {
        participants: []const model.Participant,
        root: model.Node,
        /// The minutes that the local time of the host was ahead of UTC,
        /// in which a request tells the time of the root. Null for a
        /// receiver that is no operator, and where the core that made the
        /// tree did not say.
        offset: ?i32 = null,
    };

    pub const ChatCreated = struct {
        chat: model.Chat,
    };

    pub const ChatMoved = struct {
        chat: id.ChatId,
        head: id.NodeId,
    };

    /// A participant got a binding, in the place of the one it had. A
    /// receiver that is no operator learns that something of the chat
    /// changed, so that no number is missing, and gets null for both
    /// members.
    pub const ChatBound = struct {
        chat: id.ChatId,
        participant: ?id.ParticipantId,
        binding: ?model.Binding,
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
        /// The index of the part in the node as the receiver will see it.
        part: u32,
        visibility: model.Visibility,
        /// The text added to the part; never empty.
        text: []const u8,
    };

    pub const GenerationFinished = struct {
        generation: id.GenerationId,
        /// The node that holds the text received; null when none arrived.
        node: ?id.NodeId,
        /// The provider cut the reply at its limit. The node is then
        /// marked incomplete, and where no text arrived this alone tells
        /// of the cut.
        cut: bool,
    };

    pub const GenerationCanceled = struct {
        generation: id.GenerationId,
        /// The node that holds the text received; null when none arrived.
        node: ?id.NodeId,
    };

    pub const GenerationFailed = struct {
        generation: id.GenerationId,
        category: Category,
        /// The node that keeps the text received so far; null when none arrived.
        node: ?id.NodeId,
        /// What the provider said of the fault, in its own words and its
        /// own language: text to show, never to read. Null where it said
        /// nothing, where the fault is not the provider's, and for a
        /// receiver that is no operator.
        message: ?[]const u8,

        /// Why a generation failed, in terms that do not depend on the provider.
        pub const Category = enum {
            auth,
            context_overflow,
            /// The core could not carry the generation on, on its own account.
            internal,
            /// The provider refused the request as malformed.
            invalid_request,
            /// The provider answered with what the core cannot take.
            invalid_response,
            rate_limited,
            refused,
            unavailable,
        };
    };
};
