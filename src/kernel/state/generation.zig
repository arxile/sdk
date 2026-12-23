// SPDX-License-Identifier: MPL-2.0

//! A generation in progress: the parts received so far for the node it
//! will add.

const std = @import("std");
const protocol = @import("protocol");

const Allocator = std.mem.Allocator;
const Tree = @import("tree.zig").Tree;

pub const Generation = struct {
    id: protocol.id.GenerationId,
    tree: *Tree,
    chat: protocol.id.ChatId,
    speaker: protocol.id.ParticipantId,
    /// What carries its request, the first node of that, what it took, and
    /// when it was made, for the provenance of the node the generation will
    /// add.
    carrier: protocol.model.Carrier,
    /// The reply that the request ended with, once the runtime layer tells
    /// of one.
    resumes: ?protocol.id.NodeId = null,
    first: ?protocol.id.NodeId,
    input: protocol.model.Provenance.Input,
    moment: protocol.model.Moment,
    parts: std.ArrayList(Building) = .empty,
    /// The bytes of text received in all parts.
    size: usize = 0,

    pub const Building = struct {
        hidden: bool,
        text: std.ArrayList(u8) = .empty,
    };

    pub fn destroy(generation: *Generation, gpa: Allocator) void {
        for (generation.parts.items) |*part| part.text.deinit(gpa);

        generation.parts.deinit(gpa);
        gpa.destroy(generation);
    }
};
