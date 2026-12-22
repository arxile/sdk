// SPDX-License-Identifier: MIT

//! The things a client sees: participants, chats, nodes, and their parts.

const id = @import("id.zig");

/// The role of a connection decides what it sees and what it may do.
pub const Role = union(enum) {
    /// Sees everything, hidden parts included, and may run every command.
    operator,
    /// Receives the projection for one participant and writes as it.
    participant: id.ParticipantId,
};

pub const Participant = struct {
    id: id.ParticipantId,
    kind: Kind,
    name: []const u8,

    pub const Kind = enum { human, character };
};

/// A named pointer into a tree. The path from `head` to the root is the
/// history of the chat.
pub const Chat = struct {
    id: id.ChatId,
    name: []const u8,
    head: id.NodeId,
};

pub const Visibility = union(enum) {
    all,
    /// Only these participants see the part; a thought names its author alone.
    only: []const id.ParticipantId,
};

pub const Content = union(enum) {
    text: []const u8,
};

pub const Part = struct {
    visibility: Visibility,
    content: Content,
};

/// Where a node came from, so that a client can show the edits of a message
/// and the source of a transferred one.
pub const Origin = union(enum) {
    plain,
    copy_of: id.NodeId,
    edit_of: id.NodeId,
};

/// How much of a history a generation may send, in tokens.
pub const Budget = struct {
    /// The context window of the model.
    window: u32,
    /// The part of the window left for the reply, which is also the most
    /// the reply may take; above zero and below the window.
    reserve: u32,
    /// The share of the window less the reserve that a cut leaves, in
    /// thousandths: above zero and at most a thousand.
    keep: u32 = 500,
};

/// How the request of a generated node was made. A receiver that is
/// neither an operator nor the author learns only the version: the counts
/// measure what the author sees, hidden parts included, and where the
/// history begins depends on them.
pub const Provenance = struct {
    /// The version of the assembler that made the request.
    assembler: u32,
    /// The first node of the history the request held. Null when the
    /// speaker saw no node of the path, and for such a receiver.
    first: ?id.NodeId,
    /// Null for such a receiver.
    input: ?Input,

    /// The tokens of the request.
    pub const Input = struct {
        /// What the core counted before the call: the history, and the
        /// most the wire format adds to a request. The count starts from
        /// what the provider reported for the last request of the
        /// speaker, when it reported, and estimates only what was added
        /// since.
        estimate: u64,
        /// What the provider said it took. Null when it said nothing.
        reported: ?u64,
    };
};

pub const Node = struct {
    id: id.NodeId,
    /// Null only for the root of a tree.
    parent: ?id.NodeId,
    /// Null only for the root of a tree.
    author: ?id.ParticipantId,
    parts: []const Part,
    /// Milliseconds since the Unix epoch.
    created: i64,
    origin: Origin,
    /// Set on a reply that did not come to its own end: what a canceled or
    /// failed generation left behind, and what a provider cut at the limit
    /// of the reply.
    incomplete: bool,
    /// Set on a node that a generation added.
    provenance: ?Provenance = null,
};
