// SPDX-License-Identifier: MPL-2.0

//! The contract between the kernel and what surrounds it: the types of the
//! effects it requests and of the results it takes back.

const std = @import("std");
const protocol = @import("protocol");

pub const format = @import("format.zig");

/// The kind of a fault that ends a generation.
pub const Category = protocol.event.Body.GenerationFailed.Category;
pub const NodeId = protocol.id.NodeId;
/// Names a member of `Parameters`. A format goes over all of them, and says
/// of each what becomes of it.
pub const Parameter = std.meta.FieldEnum(Parameters);
pub const Parameters = protocol.definition.Parameters;
pub const Part = protocol.model.Part;
pub const ParticipantId = protocol.id.ParticipantId;
pub const Phrases = protocol.definition.Prompt.Phrases;
pub const Placed = protocol.definition.Placed;
pub const Rendered = protocol.definition.Rendered;
pub const Role = protocol.definition.Role;
pub const blank = protocol.model.blank;
pub const whitespace = protocol.model.whitespace;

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
        /// What stands before the history. No text of a definition is
        /// blank, here and in the tail.
        head: []const Rendered = &.{},
        /// The window of the path that the budget lets in, up to the head
        /// of the chat and projected for the speaker.
        transcript: []const Turn,
        /// What stands among the last turns and after them, from the
        /// deepest. A request that goes on in a reply cut short has it
        /// before that reply, but for what would begin one.
        tail: []const Placed = &.{},
        /// The words of the turns that a format adds, in the place of its
        /// own.
        phrases: Phrases = .{},
        parameters: Parameters = .{},
    };

    pub const Turn = struct {
        /// The node that the turn is of.
        node: NodeId,
        author: ParticipantId,
        name: []const u8,
        /// What a call writes before the text of the turn, so that the
        /// speaker tells apart the others where there are several.
        label: []const u8 = "",
        /// The node did not come to its own end, and what its author says
        /// in the next turn continues it.
        incomplete: bool = false,
        /// The node of the reply that this one was made to go on in, which
        /// its request held without the `whitespace` at its end.
        resumes: ?NodeId = null,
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
    failed: Fault,

    /// Whether the item ends its answer, so that nothing follows it.
    pub fn ends(item: Item) bool {
        return switch (item) {
            .delta, .input => false,
            .finished, .truncated, .failed => true,
        };
    }

    /// Why an answer failed, and what the provider said of it.
    pub const Fault = struct {
        category: Category,
        /// The words of the provider, to be shown and never read. Empty
        /// where it said none and where the fault is not its own.
        message: []const u8 = "",

        // A fault that says nothing is written as its category.
        pub const auth: Fault = .{ .category = .auth };
        pub const context_overflow: Fault = .{ .category = .context_overflow };
        pub const internal: Fault = .{ .category = .internal };
        pub const invalid_request: Fault = .{ .category = .invalid_request };
        pub const invalid_response: Fault = .{ .category = .invalid_response };
        pub const rate_limited: Fault = .{ .category = .rate_limited };
        pub const refused: Fault = .{ .category = .refused };
        pub const unavailable: Fault = .{ .category = .unavailable };

        comptime {
            for (std.enums.values(Category)) |named| {
                const fault: Fault = @field(Fault, @tagName(named));

                if (fault.category != named or fault.message.len != 0) {
                    @compileError("`Fault." ++ @tagName(named) ++ "` is not the fault of that category alone");
                }
            }
        }
    };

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
