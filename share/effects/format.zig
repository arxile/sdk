// SPDX-License-Identifier: MPL-2.0

//! The kind of extension that speaks a provider's wire format. It turns a
//! request for a generation into the body of a call, and the chunks of the
//! answer into items. It performs no call itself: the runtime layer does.
//!
//! This interface is provisional. It takes its final shape from the formats
//! of real providers.

const std = @import("std");
const effects = @import("root.zig");

pub const DecodeError = error{Malformed} || std.mem.Allocator.Error;

pub const Decoded = struct {
    items: []const effects.Item,
    /// The end of the chunk that does not yet form an item. The caller
    /// passes it back with the next chunk.
    pending: []const u8,
};

pub const Format = struct {
    /// The result lives in `arena`.
    encode: *const fn (
        arena: std.mem.Allocator,
        request: effects.Request.Generate,
    ) std.mem.Allocator.Error![]const u8,

    /// The result lives in `arena`. A chunk may end anywhere, so `pending`
    /// carries what the previous one left.
    decode: *const fn (
        arena: std.mem.Allocator,
        pending: []const u8,
        chunk: []const u8,
    ) DecodeError!Decoded,
};
