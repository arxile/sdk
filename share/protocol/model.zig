// SPDX-License-Identifier: MIT

//! The things a client sees: participants, chats, nodes, and their parts.

const std = @import("std");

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
    /// At most one for each participant. Null for a receiver that is no
    /// operator, and for no other: a binding is replaced and never taken
    /// away.
    bindings: ?[]const Bound = &.{},
};

/// Names one version of a definition.
pub const Reference = struct {
    definition: id.DefinitionId,
    version: id.VersionId,
};

/// What a participant brings to the generations of a chat. It names
/// versions, so a later one changes nothing until it is bound as well. A
/// member that is null or empty brings nothing.
pub const Binding = union(Participant.Kind) {
    human: Human,
    character: Character,

    /// Every character may know what a human brings.
    pub const Human = struct {
        persona: ?Reference = null,
        lorebooks: []const Reference = &.{},
    };

    /// What the character generates with. No other knows it.
    pub const Character = struct {
        card: ?Reference = null,
        /// Beside the one that the card holds. Of entries that are equal,
        /// those of an earlier book go first.
        lorebooks: []const Reference = &.{},
        prompt: ?Reference = null,
        parameters: ?Reference = null,
        budget: Budget,
    };
};

/// A binding as a chat holds it.
pub const Bound = struct {
    participant: id.ParticipantId,
    /// The number of the change that set it, by which a client that
    /// replaces it says which one it knows.
    seq: u64,
    binding: Binding,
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

/// Whether a character is whitespace, by the set that the Messages API was
/// seen to count as such.
pub fn whitespace(codepoint: u21) bool {
    return switch (codepoint) {
        0x09...0x0d, 0x1c...0x20, 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => true,
        else => false,
    };
}

/// Whether a text is of whitespace alone. It stops at the first character
/// that is none. Bytes that are no text are not blank.
pub fn blank(text: []const u8) bool {
    var rest = text;

    while (rest.len != 0) {
        const len = std.unicode.utf8ByteSequenceLength(rest[0]) catch return false;

        if (len > rest.len) return false;

        const codepoint: u21 = switch (len) {
            1 => rest[0],
            2 => std.unicode.utf8Decode2(rest[0..2].*) catch return false,
            3 => std.unicode.utf8Decode3(rest[0..3].*) catch return false,
            // No whitespace takes four bytes.
            else => return false,
        };

        if (!whitespace(codepoint)) return false;

        rest = rest[len..];
    }

    return true;
}

/// What carried the request of a generation.
pub const Carrier = struct {
    /// The name of the wire format.
    format: []const u8,
    /// The model that was asked for; empty where none was.
    model: []const u8,

    pub fn eql(a: Carrier, b: Carrier) bool {
        return std.mem.eql(u8, a.format, b.format) and std.mem.eql(u8, a.model, b.model);
    }
};

/// The moment of a request, by which what it held after its history can be
/// written again.
pub const Moment = struct {
    /// Milliseconds since the Unix epoch.
    time: i64,
    /// The minutes that the local time was ahead of UTC. Null for every
    /// receiver that is no operator, since it tells where the host is.
    offset: ?i32,
    /// Decides what the macros of chance gave.
    seed: u32,
};

/// How a generated node was made. A receiver that is neither an operator
/// nor the author learns only the version: the counts measure what the
/// author sees, hidden parts included, where the history begins depends on
/// them, and what the author is bound to no other knows.
pub const Provenance = struct {
    /// The version of the assembler that made the request.
    assembler: u32,
    /// The reply cut short that the request ended with, for the provider to
    /// go on in. It was sent without the `whitespace` at its end, so the
    /// text of this node goes on in the place of that. Null for a request
    /// that ended otherwise. A receiver that is neither an operator nor the
    /// author learns it of the parent of this node alone: of a reply further
    /// back it would learn that the author saw nothing of what lies between.
    resumes: ?id.NodeId = null,
    /// The first node of the history the request held. Null when the
    /// speaker saw no node of the path, and for such a receiver.
    first: ?id.NodeId,
    /// Null for such a receiver.
    input: ?Input,
    /// Null for every receiver that is no operator, and where the core that
    /// added the node did not say.
    carrier: ?Carrier = null,
    /// What the speaker and the humans of the chat were bound to when the
    /// generation began. Null for such a receiver, and where the core that
    /// added the node did not say.
    bindings: ?[]const Bound = null,
    /// Null for such a receiver, and where the core that added the node did
    /// not say.
    moment: ?Moment = null,

    /// The tokens of the request.
    pub const Input = struct {
        /// What the core counted before the call: the head, the history,
        /// the tail, and the most the wire format adds to a request. The
        /// count starts from what the provider reported for the last
        /// request of the speaker, when it reported and the carrier and
        /// the assembler are still the same, and estimates only what was
        /// added since.
        estimate: u64,
        /// What the provider said it took. Null when it said nothing.
        reported: ?u64,
        /// What the texts before the history and after it were estimated
        /// at.
        head: u64 = 0,
        tail: u64 = 0,
        /// The history was cut for want of room, now or before, and the
        /// examples of the card left the request with what was cut. They
        /// stay out of the requests that follow on the path.
        lean: bool = false,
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
