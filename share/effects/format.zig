// SPDX-License-Identifier: MPL-2.0

//! The kind of extension that speaks a provider's wire format. It turns a
//! request for a generation into a call, and the chunks of the answer into
//! items. It performs no call itself: the runtime layer does.

const std = @import("std");
const effects = @import("root.zig");

const Allocator = std.mem.Allocator;

pub const DecodeError = error{Malformed} || Allocator.Error;

/// Where a format stands in a frame that it has not seen whole. The word
/// means something to its format alone, and `.start` is where every format
/// stands before the first byte of an answer.
pub const Scan = enum(u64) { start = 0, _ };

pub const Framed = struct {
    scan: Scan,
    /// The bytes of the chunk up to the end of the last frame that it
    /// completes, and nothing when it completes none.
    done: usize,
};

pub const Decoded = struct {
    /// An item that ends the answer is the last.
    items: []const effects.Item,
    /// What the format remembers of the answer so far. The caller passes
    /// it back as it is.
    state: []const u8,
};

/// What a turn takes of a context window.
pub const Cost = struct {
    tokens: u32,
    /// False for an estimate, for which a budget keeps a margin.
    exact: bool,

    pub const nothing: Cost = .{ .tokens = 0, .exact = true };
};

/// How a format counts a request. The three travel together, so that the
/// turns of one format are never counted with what another adds. Each is a
/// pure function, because the kernel calls it and performs no input or
/// output.
pub const Measure = struct {
    /// Counts a turn as a call by `speaker` would carry it.
    turn: *const fn (speaker: effects.ParticipantId, turn: effects.Request.Turn) Cost,
    /// Counts a text that stands in the head or in the tail.
    text: *const fn (text: []const u8) Cost,
    /// The most a format adds to a request beside those, such as a turn of
    /// its own that opens or closes one, in the words of `phrases` where
    /// they have some. The kernel sees none of that and counts it with
    /// every request, so what a format adds is counted at its most, and a
    /// request that gets less is counted high.
    added: *const fn (phrases: effects.Phrases) Cost,
};

/// What a call takes from the connection it is made over.
pub const Target = struct {
    /// The model, as the endpoint names it. It is text, which the nodes
    /// that a generation adds keep.
    model: []const u8 = "",
    quirks: Quirks = .{},
};

/// What an endpoint does otherwise than its API has it. A quirk names a
/// behavior and never a server.
pub const Quirks = struct {
    /// The endpoint continues a reply that ends its request, so a request
    /// ends with a reply that was cut short. Without it a request never
    /// ends with a turn of the speaker.
    prefill: bool = false,
    /// The endpoint knows the limit of a reply only as `max_tokens`, the
    /// name that Chat Completions gave it first.
    max_tokens: bool = false,
    /// The endpoint knows the penalty of a repetition only as
    /// `repeat_penalty`.
    repeat_penalty: bool = false,
    /// The endpoint speaks the Messages API and takes the parameters by
    /// which a model chooses its words, which that API refuses.
    sampling: bool = false,
    /// The endpoint takes a system text among the messages. Without it one
    /// that stands there goes as a turn of another, since many servers
    /// take such a text only before the first message.
    system_inside: bool = false,
};

pub const Quirk = std.meta.FieldEnum(Quirks);

pub const Header = struct {
    name: []const u8,
    value: []const u8,

    /// Says that the body of a call is one JSON value.
    pub const json: Header = .{ .name = "content-type", .value = "application/json" };
};

/// A call as the transport makes it. A format is not trusted with where a
/// call goes, so the transport refuses one that breaks what is said here.
pub const Call = struct {
    /// What follows the address of the connection: nothing, or a path that
    /// begins with a slash and does not climb.
    path: []const u8 = "",
    /// None that the transport writes itself, such as `host`, and none
    /// under which the key travels.
    headers: []const Header = &.{},
    /// Null for a call that carries no key.
    key: ?Key = null,
    body: []const u8,
    /// The node of the reply cut short that the request ends with, for the
    /// provider to go on in, without the `whitespace` at its end. Null for
    /// a request that ends otherwise.
    resumes: ?effects.NodeId = null,

    /// How the key of the connection travels. A format never holds the key:
    /// the transport writes it after `prefix` as the value of `header`.
    pub const Key = struct {
        header: []const u8,
        prefix: []const u8 = "",

        /// The key as a bearer token (RFC 6750, section 2.1).
        pub const bearer: Key = .{ .header = "authorization", .prefix = "Bearer " };
    };
};

pub const Format = struct {
    /// The name by which a host chooses the format, and a node remembers
    /// what its request was written in.
    name: []const u8,

    measure: Measure,

    /// The result lives in `arena`.
    encode: *const fn (
        arena: Allocator,
        target: Target,
        request: effects.Request.Generate,
    ) Allocator.Error!Call,

    /// Finds the frames that a chunk completes, a frame being what the
    /// format reads whole: an event, a line. It looks at the chunk alone,
    /// so its work does not grow with what came before, and `scan` is what
    /// it returned for the chunk before.
    frame: *const fn (scan: Scan, chunk: []const u8) error{Malformed}!Framed,

    /// Reads whole frames, which begin where the frames of the last call
    /// ended. `state` is what that call returned, and empty before the
    /// first. The result lives in `arena` and in `frames`, and the state
    /// it returns may be the one it was given.
    decode: *const fn (
        arena: Allocator,
        state: []const u8,
        frames: []const u8,
    ) DecodeError!Decoded,

    /// Says how an answer ends whose stream ended before an item ended it:
    /// the item is one that ends an answer. `state` is what the last call
    /// of `decode` returned, and a frame that the end cut short is lost.
    end: *const fn (arena: Allocator, state: []const u8) DecodeError!effects.Item,

    /// Reads an answer that is no success into its fault: the kind, and
    /// the words of the provider where the body holds them. A body that
    /// the format cannot read leaves the status to say the kind, so
    /// `arena` running out is no error. The result lives in `arena` and
    /// in `body`.
    refuse: *const fn (
        arena: Allocator,
        status: u16,
        body: []const u8,
    ) effects.Item.Fault,
};

/// What a call carries of its answer from chunk to chunk: the side of
/// `frame` and `decode` that calls them. Only the bytes of a frame that
/// is not whole yet are kept, and they are joined once, when it is.
pub const Stream = struct {
    scan: Scan = .start,
    state: std.ArrayList(u8) = .empty,
    /// The bytes after the last whole frame.
    held: std.ArrayList(u8) = .empty,
    /// An item ended the answer, or the stream cannot go on. Nothing more
    /// comes of it, and the format is asked nothing more.
    closed: bool = false,

    /// Why a stream cannot go on.
    pub const Fault = enum {
        /// The format claims more of a chunk than the chunk holds, which
        /// is no fault of the provider.
        broken,
        out_of_memory,
        /// What does not yet form a frame is more than the caller allows.
        overlong,
    };

    pub const Next = struct {
        items: []const effects.Item,
        /// The items stand whatever the fault is: it came after them.
        fault: ?Fault = null,
    };

    pub fn deinit(stream: *Stream, gpa: Allocator) void {
        stream.state.deinit(gpa);
        stream.held.deinit(gpa);
    }

    /// Takes the next chunk of the answer. `limit` bounds the bytes the
    /// stream keeps between two chunks. The items live in `arena` and in
    /// `chunk`, never in the stream, which the caller may free before it
    /// looks at them. A failed call leaves the stream as it was.
    pub fn next(
        stream: *Stream,
        gpa: Allocator,
        arena: Allocator,
        format: Format,
        chunk: []const u8,
        limit: usize,
    ) DecodeError!Next {
        if (stream.closed) return .{ .items = &.{} };

        const framed = try format.frame(stream.scan, chunk);

        if (framed.done > chunk.len) return stream.fail(&.{}, .broken);

        if (framed.done == 0) {
            // Checked before the bytes are kept, so that an answer of one
            // endless frame costs no more than the limit.
            if (stream.state.items.len + stream.held.items.len + chunk.len > limit) return stream.fail(&.{}, .overlong);

            stream.held.appendSlice(gpa, chunk) catch return stream.fail(&.{}, .out_of_memory);
            stream.scan = framed.scan;

            return .{ .items = &.{} };
        }

        const whole = chunk[0..framed.done];
        const rest = chunk[framed.done..];
        const held = stream.held.items;

        const frames: []const u8 = if (held.len == 0) whole else try std.mem.concat(arena, u8, &.{ held, whole });
        const decoded = try format.decode(arena, stream.state.items, frames);

        for (decoded.items, 1..) |item, count| {
            if (!item.ends()) continue;

            stream.closed = true;

            return .{ .items = decoded.items[0..count] };
        }

        if (decoded.state.len + rest.len > limit) return stream.fail(decoded.items, .overlong);

        stream.keep(gpa, decoded.state, rest) catch return stream.fail(decoded.items, .out_of_memory);
        stream.scan = framed.scan;

        return .{ .items = decoded.items };
    }

    /// The stream of the answer ended. Returns the item that ends the
    /// answer, or null when an item ended it before.
    pub fn end(stream: *Stream, arena: Allocator, format: Format) DecodeError!?effects.Item {
        if (stream.closed) return null;

        const last = try format.end(arena, stream.state.items);

        // The format broke its word, and the answer is left to end.
        if (!last.ends()) return error.Malformed;

        stream.closed = true;

        return last;
    }

    fn fail(stream: *Stream, items: []const effects.Item, fault: Fault) Next {
        stream.closed = true;

        return .{ .items = items, .fault = fault };
    }

    /// Replaces what the stream keeps, or changes nothing.
    fn keep(stream: *Stream, gpa: Allocator, state: []const u8, rest: []const u8) Allocator.Error!void {
        // A format may return the state it was given, which then stays
        // where it is.
        const same = state.ptr == stream.state.items.ptr;

        if (!same) try stream.state.ensureTotalCapacity(gpa, state.len);

        try stream.held.ensureTotalCapacity(gpa, rest.len);

        if (same) {
            stream.state.items.len = state.len;
        } else {
            stream.state.clearRetainingCapacity();
            stream.state.appendSliceAssumeCapacity(state);
        }

        stream.held.clearRetainingCapacity();
        stream.held.appendSliceAssumeCapacity(rest);
    }
};

/// What the tests of the formats share. Outside a test it is nothing,
/// because `std.testing` compiles in a test alone.
pub const check = if (@import("builtin").is_test) struct {
    /// Reads an answer that arrives in `chunks`, as a call does, and whose
    /// stream goes on after them. The items live in `arena` and in the
    /// chunks.
    pub fn read(arena: Allocator, format: Format, chunks: []const []const u8) DecodeError![]const effects.Item {
        return take(arena, format, chunks, .more);
    }

    /// As `read`, for an answer whose stream ends after `chunks`.
    pub fn readAll(arena: Allocator, format: Format, chunks: []const []const u8) DecodeError![]const effects.Item {
        return take(arena, format, chunks, .end);
    }

    fn take(arena: Allocator, format: Format, chunks: []const []const u8, after: enum { end, more }) DecodeError![]const effects.Item {
        var stream: Stream = .{};
        defer stream.deinit(testing.allocator);

        var items: std.ArrayList(effects.Item) = .empty;

        for (chunks) |chunk| {
            const next = try stream.next(testing.allocator, arena, format, chunk, std.math.maxInt(usize));

            try items.appendSlice(arena, next.items);

            if (next.fault != null) return error.OutOfMemory;
        }

        if (after == .end) {
            if (try stream.end(arena, format)) |last| try items.append(arena, last);
        }

        return items.items;
    }

    /// Expects that `answer` reads as `items`, whole and cut in two
    /// anywhere.
    pub fn expectItems(format: Format, items: []const effects.Item, answer: []const u8) !void {
        for (0..answer.len + 1) |cut| {
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();

            try testing.expectEqualDeep(items, try read(arena.allocator(), format, &.{ answer[0..cut], answer[cut..] }));
        }
    }

    /// Expects that none of `answers` can be read.
    pub fn expectMalformed(format: Format, answers: []const []const u8) !void {
        for (answers) |answer| {
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();

            try testing.expectError(error.Malformed, read(arena.allocator(), format, &.{answer}));
        }
    }

    /// An input for `fuzz`, as that takes it apart again: the length of
    /// the text, the text, and where it is cut.
    pub fn seed(comptime text: []const u8, comptime cut: u64) []const u8 {
        const len = comptime std.mem.toBytes(std.mem.nativeToLittle(u32, text.len));
        const at = comptime std.mem.toBytes(std.mem.nativeToLittle(u64, cut));

        return comptime len ++ text ++ at;
    }

    /// The check that every format passes, which a test hands to
    /// `std.testing.fuzz` with the format: reading arbitrary bytes does
    /// not crash, and what decodes whole decodes into the same items cut
    /// in two and a byte at a time.
    pub fn fuzz(format: Format, smith: *std.testing.Smith) anyerror!void {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();

        var bytes: [2048]u8 = undefined;
        var singles: [bytes.len][]const u8 = undefined;

        const len = smith.slice(&bytes);
        const cut = smith.valueRangeAtMost(u32, 0, len);

        for (singles[0..len], 0..) |*single, at| single.* = bytes[at..][0..1];

        _ = format.refuse(arena.allocator(), 400, bytes[0..len]);

        const whole = readAll(arena.allocator(), format, &.{bytes[0..len]}) catch return;
        const halved = try readAll(arena.allocator(), format, &.{ bytes[0..cut], bytes[cut..len] });
        const single = try readAll(arena.allocator(), format, singles[0..len]);

        try testing.expectEqualDeep(whole, halved);
        try testing.expectEqualDeep(whole, single);
    }
} else struct {};

const testing = std.testing;

/// A format of lines for the tests below, each line a delta of its text.
/// It counts what it is asked to read.
const Lines = struct {
    var scanned: usize = 0;
    var decoded: usize = 0;

    const format: Format = .{
        .name = "a format",
        .measure = undefined,
        .encode = undefined,
        .frame = frame,
        .decode = decode,
        .end = end,
        .refuse = undefined,
    };

    fn end(arena: Allocator, state: []const u8) DecodeError!effects.Item {
        _ = arena;
        _ = state;

        return .truncated;
    }

    fn frame(scan: Scan, chunk: []const u8) error{Malformed}!Framed {
        scanned += chunk.len;

        const last = std.mem.findScalarLast(u8, chunk, '\n') orelse return .{ .scan = scan, .done = 0 };

        return .{ .scan = scan, .done = last + 1 };
    }

    fn decode(arena: Allocator, state: []const u8, frames: []const u8) DecodeError!Decoded {
        decoded += frames.len;

        var items: std.ArrayList(effects.Item) = .empty;
        var lines = std.mem.splitScalar(u8, frames[0 .. frames.len - 1], '\n');

        while (lines.next()) |line| {
            if (std.mem.eql(u8, line, "end")) {
                try items.append(arena, .finished);
            } else {
                try items.append(arena, .{ .delta = .{ .part = 0, .hidden = false, .text = line } });
            }
        }

        return .{ .items = items.items, .state = state };
    }
};

test "a stream joins a frame once it is whole, and hands out nothing after the end of an answer" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const items = try check.read(arena.allocator(), Lines.format, &.{ "on", "e\ntwo\nth", "", "ree\nend\nfour\n", "five\n" });

    try testing.expectEqual(4, items.len);
    try testing.expectEqualStrings("one", items[0].delta.text);
    try testing.expectEqualStrings("two", items[1].delta.text);
    try testing.expectEqualStrings("three", items[2].delta.text);
    try testing.expectEqual(.finished, items[3]);
}

test "a format that finds more in a chunk than the chunk holds fails the stream" {
    const Lying = struct {
        fn frame(scan: Scan, chunk: []const u8) error{Malformed}!Framed {
            return .{ .scan = scan, .done = chunk.len + 1 };
        }
    };

    var format = Lines.format;

    format.frame = Lying.frame;

    for ([_][]const u8{ "one\n", "" }) |chunk| {
        var stream: Stream = .{};
        defer stream.deinit(testing.allocator);

        const next = try stream.next(testing.allocator, testing.failing_allocator, format, chunk, 64);

        try testing.expectEqual(.broken, next.fault.?);
        try testing.expect(stream.closed);
    }
}

test "the end of a stream ends an answer that no item ended, and loses the frame it cut short" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const cut = try check.readAll(arena.allocator(), Lines.format, &.{"one\ntw"});

    try testing.expectEqual(2, cut.len);
    try testing.expectEqualStrings("one", cut[0].delta.text);
    try testing.expectEqual(.truncated, cut[1]);

    const ended = try check.readAll(arena.allocator(), Lines.format, &.{"one\nend\n"});

    try testing.expectEqual(2, ended.len);
    try testing.expectEqual(.finished, ended[1]);

    const none = try check.readAll(arena.allocator(), Lines.format, &.{});

    try testing.expectEqual(1, none.len);
    try testing.expectEqual(.truncated, none[0]);
}

test "a frame that does not end costs the work of its bytes once, and stops at the limit" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var stream: Stream = .{};
    defer stream.deinit(testing.allocator);

    const limit = 4096;

    Lines.scanned = 0;
    Lines.decoded = 0;

    for (0..limit) |_| {
        const next = try stream.next(testing.allocator, arena.allocator(), Lines.format, "x", limit);

        try testing.expectEqual(0, next.items.len);
        try testing.expectEqual(null, next.fault);
    }

    // The byte past the limit is not kept, and nothing was read twice.
    const over = try stream.next(testing.allocator, arena.allocator(), Lines.format, "x", limit);

    try testing.expectEqual(.overlong, over.fault.?);
    try testing.expectEqual(limit, stream.held.items.len);
    try testing.expectEqual(limit + 1, Lines.scanned);
    try testing.expectEqual(0, Lines.decoded);

    const after = try stream.next(testing.allocator, arena.allocator(), Lines.format, "\n", limit);

    try testing.expectEqual(0, after.items.len);
}

test "the items before what is too long to keep stand" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var stream: Stream = .{};
    defer stream.deinit(testing.allocator);

    const next = try stream.next(testing.allocator, arena.allocator(), Lines.format, "one\ntoo long", 4);

    try testing.expectEqual(1, next.items.len);
    try testing.expectEqualStrings("one", next.items[0].delta.text);
    try testing.expectEqual(.overlong, next.fault.?);
}

test "a stream that cannot keep what a chunk leaves hands out its items, and changes nothing before that" {
    // More than the stream holds after its first chunk, so that keeping it
    // takes memory.
    const rest: [256]u8 = @splat('w');

    const attempt = struct {
        fn attempt(gpa: Allocator, tail: []const u8) !void {
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();

            var stream: Stream = .{};
            defer stream.deinit(gpa);

            const first = try stream.next(gpa, arena.allocator(), Lines.format, "on", 1024);

            if (first.fault) |fault| {
                try testing.expectEqual(.out_of_memory, fault);
                try testing.expectEqual(0, stream.held.items.len);

                return error.OutOfMemory;
            }

            const second = try stream.next(gpa, arena.allocator(), Lines.format, tail, 1024);

            try testing.expectEqual(1, second.items.len);
            try testing.expectEqualStrings("one", second.items[0].delta.text);

            if (second.fault) |fault| {
                try testing.expectEqual(.out_of_memory, fault);
                try testing.expectEqualStrings("on", stream.held.items);

                return error.OutOfMemory;
            }

            try testing.expectEqualStrings(tail[2..], stream.held.items);
        }
    }.attempt;

    try testing.checkAllAllocationFailures(testing.allocator, attempt, .{"e\n" ++ rest});
}
