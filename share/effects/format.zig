// SPDX-License-Identifier: MPL-2.0

//! The kind of extension that speaks a provider's wire format. It turns a
//! request for a generation into a call, and the chunks of the answer into
//! items. It performs no call itself: the runtime layer does.

const std = @import("std");
const effects = @import("root.zig");

const Allocator = std.mem.Allocator;

pub const DecodeError = error{Malformed} || Allocator.Error;

pub const Decoded = struct {
    items: []const effects.Item,
    /// What the format carries to the next chunk: the bytes that do not yet
    /// form an item, and whatever it must remember of the answer so far.
    /// The caller passes it back as it is, and the first chunk has none.
    pending: []const u8,
};

/// What a turn takes of a context window.
pub const Cost = struct {
    tokens: u32,
    /// False for an estimate, for which a budget keeps a margin.
    exact: bool,
};

/// Counts a turn as a call by `speaker` would carry it. It is a pure
/// function, because the kernel calls it and performs no input or output.
pub const Measure = *const fn (speaker: effects.ParticipantId, turn: effects.Request.Turn) Cost;

/// What a call takes from the connection it is made over.
pub const Target = struct {
    /// The model, as the endpoint names it.
    model: []const u8 = "",
    /// The endpoint continues a reply that ends its request. Without it a
    /// request never ends with a turn of the speaker.
    prefill: bool = false,
    /// The endpoint knows the limit of a reply only as `max_tokens`, the
    /// name that Chat Completions gave it first.
    max_tokens: bool = false,
};

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

/// A call as the transport makes it.
pub const Call = struct {
    /// What follows the address of the connection.
    path: []const u8 = "",
    headers: []const Header = &.{},
    /// Null for a call that carries no key.
    key: ?Key = null,
    body: []const u8,

    /// How the key of the connection travels. A format never holds the key:
    /// the transport writes it after `prefix` as the value of `header`.
    pub const Key = struct {
        header: []const u8,
        prefix: []const u8 = "",
    };
};

pub const Format = struct {
    measure: Measure,

    /// The result lives in `arena`.
    encode: *const fn (
        arena: Allocator,
        target: Target,
        request: effects.Request.Generate,
    ) Allocator.Error!Call,

    /// The result lives in `arena`. A chunk may end anywhere, so `pending`
    /// carries what the previous one left.
    decode: *const fn (
        arena: Allocator,
        pending: []const u8,
        chunk: []const u8,
    ) DecodeError!Decoded,

    /// Reads an answer that is no success into the kind of its fault. A
    /// body that the format cannot read leaves the status to say it, so
    /// `arena` running out is no error.
    refuse: *const fn (
        arena: Allocator,
        status: u16,
        body: []const u8,
    ) effects.Category,
};

/// What the tests of the formats share. Outside a test it is nothing,
/// because `std.testing` compiles in a test alone.
pub const check = if (@import("builtin").is_test) struct {
    /// An input for `fuzz`, as that takes it apart again: the length of
    /// the text, the text, and where it is cut.
    pub fn seed(comptime text: []const u8, comptime cut: u64) []const u8 {
        const whole = comptime whole: {
            var len: [4]u8 = undefined;
            var at: [8]u8 = undefined;

            std.mem.writeInt(u32, &len, text.len, .little);
            std.mem.writeInt(u64, &at, cut, .little);

            break :whole len ++ text[0..text.len].* ++ at;
        };

        return &whole;
    }

    /// The check that every format passes, which a test hands to
    /// `std.testing.fuzz` with the format: reading arbitrary bytes does
    /// not crash, and what decodes whole decodes in two pieces into the
    /// same items.
    pub fn fuzz(format: Format, smith: *std.testing.Smith) anyerror!void {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();

        var bytes: [2048]u8 = undefined;

        const len = smith.slice(&bytes);
        const cut = smith.valueRangeAtMost(u32, 0, len);

        _ = format.refuse(arena.allocator(), 400, bytes[0..len]);

        const whole = format.decode(arena.allocator(), "", bytes[0..len]) catch return;
        const head = try format.decode(arena.allocator(), "", bytes[0..cut]);
        const tail = try format.decode(arena.allocator(), head.pending, bytes[cut..len]);
        const items = try std.mem.concat(arena.allocator(), effects.Item, &.{ head.items, tail.items });

        try std.testing.expectEqualDeep(whole.items, items);
    }
} else struct {};
