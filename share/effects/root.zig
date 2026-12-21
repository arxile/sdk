// SPDX-License-Identifier: MPL-2.0

//! The contract between the kernel and what surrounds it: the types of the
//! effects it requests and of the results it takes back.

const std = @import("std");
const protocol = @import("protocol");

pub const format = @import("format.zig");

/// The kind of a fault that ends a generation.
pub const Category = protocol.event.Body.GenerationFailed.Category;
pub const ParticipantId = protocol.id.ParticipantId;
pub const Part = protocol.model.Part;

const GenerationId = protocol.id.GenerationId;

/// What the kernel asks the runtime layer to do.
pub const Request = union(enum) {
    generate: Generate,
    cancel: Cancel,

    pub const Generate = struct {
        generation: GenerationId,
        /// The participant that speaks.
        speaker: ParticipantId,
        /// The tokens the reply may take at most.
        reply: u32,
        /// The window of the path that the budget lets in, up to the head
        /// and projected for the speaker.
        transcript: []const Turn,
    };

    pub const Turn = struct {
        author: ParticipantId,
        name: []const u8,
        /// The node did not come to its own end, and what its author says
        /// in the next turn continues it.
        incomplete: bool = false,
        parts: []const Part,
    };

    pub const Cancel = struct {
        generation: GenerationId,
    };
};

/// What the runtime layer reports about a generation it was asked for.
pub const Result = struct {
    generation: GenerationId,
    item: Item,
};

pub const Item = union(enum) {
    delta: Delta,
    /// The tokens the provider took for the request. A provider may say it
    /// at any point of an answer; the first time counts.
    input: u64,
    finished,
    /// The provider cut the answer at the limit of the reply, so the text
    /// stops where the reply did not.
    truncated,
    failed: Category,

    /// Text added to one part of the node being generated.
    pub const Delta = struct {
        /// The index of the part; parts appear in order.
        part: u32,
        /// A hidden part is seen by the speaker alone.
        hidden: bool,
        /// Never empty, and whole characters of UTF-8.
        text: []const u8,
    };
};

test {
    std.testing.refAllDecls(@This());
}
