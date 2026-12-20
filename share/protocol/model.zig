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
    edit_of: id.NodeId,
    copy_of: id.NodeId,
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
    /// Set on what a canceled or failed generation left behind.
    incomplete: bool,
};
