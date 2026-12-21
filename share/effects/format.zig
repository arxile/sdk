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

/// What a turn takes of a context window.
pub const Cost = struct {
    tokens: u32,
    /// False for an estimate, for which a budget keeps a margin.
    exact: bool,
};

/// Counts a turn as a call would carry it. It is a pure function, because
/// the kernel calls it and performs no input or output.
pub const Measure = *const fn (turn: effects.Request.Turn) Cost;

pub const Format = struct {
    measure: Measure,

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
