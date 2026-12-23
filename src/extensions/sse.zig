// SPDX-License-Identifier: MPL-2.0

//! The event stream of the HTML Standard, section "Server-sent events", in
//! which providers frame a streamed answer. The `id` and `retry` fields
//! serve a reconnection, and a call is never resumed, so both are dropped.
//! An event that the end of a stream cuts short is dropped as well, as the
//! standard has it.

const std = @import("std");
const effects = @import("effects");

const Allocator = std.mem.Allocator;
const DecodeError = effects.format.DecodeError;
const Framed = effects.format.Framed;
const Item = effects.Item;
const Scan = effects.format.Scan;

pub const Event = struct {
    /// The `event` field; empty when the event has none.
    name: []const u8,
    /// The `data` fields, joined by line feeds.
    data: []const u8,
};

/// The byte order mark that may begin a stream.
const mark = "\xef\xbb\xbf";

/// The bytes that end a line, each of them alone or the two in this order.
const line_ends: []const u8 = "\r\n";

/// Where the scan of a stream stands between two of its bytes.
const Position = enum(u64) {
    /// Before the first byte, where the mark may begin.
    fresh = @backingInt(Scan.start),
    /// After the first and after the second byte of the mark.
    mark1,
    mark2,
    line_start,
    /// At the start of a line, after a carriage return: a line feed here
    /// is the rest of the same line end.
    after_cr,
    in_line,
};

/// Finds the events that a chunk completes: a frame is an event, which the
/// end of an empty line ends. A carriage return ends a line at once, and a
/// line feed that follows it is passed over when it comes, so the last
/// event of a stream waits for no byte after it.
pub fn frame(scan: Scan, chunk: []const u8) error{Malformed}!Framed {
    var position = std.enums.fromInt(Position, @backingInt(scan)) orelse return error.Malformed;
    var done: usize = 0;
    var at: usize = 0;

    while (at < chunk.len) {
        const byte = chunk[at];

        at += 1;

        switch (byte) {
            '\n' => {
                if (position == .fresh or position == .line_start) done = at;

                position = .line_start;
            },
            '\r' => {
                if (position == .fresh or position == .line_start or position == .after_cr) done = at;

                position = .after_cr;
            },
            else => {
                position = switch (position) {
                    .fresh => if (byte == mark[0]) .mark1 else .in_line,
                    .mark1 => if (byte == mark[1]) .mark2 else .in_line,
                    .mark2 => if (byte == mark[2]) .line_start else .in_line,
                    .line_start, .after_cr, .in_line => .in_line,
                };

                // Inside a line only its end changes anything.
                if (position == .in_line) at = std.mem.findAnyPos(u8, chunk, at, line_ends) orelse chunk.len;
            },
        }
    }

    return .{ .scan = @fromBackingInt(@backingInt(position)), .done = done };
}

/// Reads the events of `text`, which ends where an event does. The events
/// live in `text` and in `arena`.
pub fn parse(arena: Allocator, text: []const u8) Allocator.Error![]const Event {
    var events: std.ArrayList(Event) = .empty;
    var lines: Lines = .{ .rest = text };
    var name: []const u8 = "";
    var data: Data = .{};

    while (lines.next()) |line| {
        // An empty line ends an event, and one without data is dropped.
        if (line.len == 0) {
            if (data.text()) |joined| try events.append(arena, .{ .name = name, .data = joined });

            name = "";
            data = .{};

            continue;
        }

        const field, const value = split(line);

        switch (std.meta.stringToEnum(Field, field) orelse continue) {
            .event => name = value,
            .data => try data.add(arena, value),
            .id, .retry => {},
        }
    }

    return events.items;
}

/// The decoder of a format whose answer is an event stream. `State` is what
/// the format remembers of an answer from event to event; it begins as
/// `.{}`, holds no text, and has a method
/// `take(*State, Allocator, *std.ArrayList(Item), Event) DecodeError!?Item`,
/// which adds what an event tells to the items and returns the item that
/// ends the answer, when the event ends it. What follows that end tells
/// nothing, and the format is not asked about it. A second method,
/// `cut(State) Item`, says how an answer ends whose stream ended before an
/// event ended it.
pub fn Reader(comptime State: type) type {
    return struct {
        pub fn end(arena: Allocator, state: []const u8) DecodeError!Item {
            const kept = try remembered(arena, state);

            return kept.cut();
        }

        pub fn decode(arena: Allocator, state: []const u8, frames: []const u8) DecodeError!effects.format.Decoded {
            // The mark may stand before the first event, and there whole: a
            // stream that began with a part of it began with text.
            const text = if (state.len == 0) std.mem.cutPrefix(u8, frames, mark) orelse frames else frames;

            var kept = try remembered(arena, state);
            var items: std.ArrayList(Item) = .empty;

            for (try parse(arena, text)) |event| {
                try checkBounds(arena, event.data);

                const last = try kept.take(arena, &items, event) orelse continue;

                try items.append(arena, last);

                break;
            }

            return .{ .items = items.items, .state = try std.json.Stringify.valueAlloc(arena, kept, .{}) };
        }

        /// Nothing is remembered before the first event.
        fn remembered(arena: Allocator, state: []const u8) DecodeError!State {
            return if (state.len == 0) .{} else json(State, arena, state, own);
        }
    };
}

/// How deep the values of an event may nest, and how many it may hold. The
/// parser of the standard library keeps up to three hundred bytes for a
/// value that takes one to write, so what an event takes to read is not
/// bounded by its length.
const max_depth: usize = 64;
const max_values: usize = 1 << 16;

/// Refuses JSON that is beyond the bounds. Data that is no JSON is the
/// format's to judge.
fn checkBounds(arena: Allocator, data: []const u8) DecodeError!void {
    var scanner: std.json.Scanner = .initCompleteInput(arena, data);
    defer scanner.deinit();

    var values: usize = 0;

    while (true) {
        const token = scanner.next() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };

        switch (token) {
            .end_of_document => return,
            // A text comes in as many pieces as it has escapes, and the
            // last of them is the value.
            .array_end,
            .object_end,
            .partial_string,
            .partial_string_escaped_1,
            .partial_string_escaped_2,
            .partial_string_escaped_3,
            .partial_string_escaped_4,
            => {},
            else => values += 1,
        }

        if (scanner.stackHeight() > max_depth or values > max_values) return error.Malformed;
    }
}

/// How the formats read what a provider wrote: a field they do not know
/// is one the provider added since.
pub const lenient: std.json.ParseOptions = .{ .ignore_unknown_fields = true };

/// How a reader reads the state it wrote: a copy of every value, so that
/// nothing of a result lies in the state that the caller holds.
const own: std.json.ParseOptions = .{ .allocate = .alloc_always };

/// The kind of an event whose data names it in a `type`, or null for a
/// kind that `Kind` lacks, since a provider adds kinds without a new
/// version. An event of such a kind may carry anything, data that is no
/// JSON among it, and is told from a broken event of a known kind by the
/// name the stream gives it.
pub fn kind(comptime Kind: type, arena: Allocator, event: Event) DecodeError!?Kind {
    const head = json(struct { type: []const u8 }, arena, event.data, lenient) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Malformed => return if (std.meta.stringToEnum(Kind, event.name) == null) null else error.Malformed,
    };

    return std.meta.stringToEnum(Kind, head.type);
}

/// Reads JSON that a provider or a format wrote into `T`. The result lives
/// in `arena` and in `text`.
pub fn json(comptime T: type, arena: Allocator, text: []const u8, options: std.json.ParseOptions) DecodeError!T {
    return std.json.parseFromSliceLeaky(T, arena, text, options) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Malformed,
    };
}

const Field = enum { data, event, id, retry };

/// The name and the value of a field. A line that begins with a colon is a
/// comment, which this reads as a field without a name.
fn split(line: []const u8) struct { []const u8, []const u8 } {
    const field, const value = std.mem.cutScalar(u8, line, ':') orelse return .{ line, "" };

    return .{ field, std.mem.cutPrefix(u8, value, " ") orelse value };
}

const Lines = struct {
    rest: []const u8,

    /// The next line that has its end, without that end.
    fn next(lines: *Lines) ?[]const u8 {
        const rest = lines.rest;
        const end = std.mem.findAny(u8, rest, line_ends) orelse return null;
        const after = rest[end..];

        lines.rest = std.mem.cutPrefix(u8, after, "\r\n") orelse after[1..];

        return rest[0..end];
    }
};

/// The data of one event. A single line is taken as it lies in the text,
/// and only a second one makes a copy.
const Data = struct {
    first: ?[]const u8 = null,
    joined: std.ArrayList(u8) = .empty,

    fn add(data: *Data, arena: Allocator, line: []const u8) Allocator.Error!void {
        const first = data.first orelse {
            data.first = line;

            return;
        };

        if (data.joined.items.len == 0) try data.joined.appendSlice(arena, first);

        try data.joined.print(arena, "\n{s}", .{line});
    }

    /// Null for an event without a `data` field.
    fn text(data: *const Data) ?[]const u8 {
        const first = data.first orelse return null;

        return if (data.joined.items.len == 0) first else data.joined.items;
    }
};

const testing = std.testing;

const check = effects.format.check;

/// A format for the tests below, whose items say the events of a stream:
/// a visible delta of the data, after a hidden one of the name when the
/// event has one. An event named `end` ends the answer.
const echo: effects.format.Format = .{
    .name = "echo",
    .measure = undefined,
    .encode = undefined,
    .frame = frame,
    .decode = Reader(Echo).decode,
    .end = Reader(Echo).end,
    .refuse = refuseNothing,
};

const Echo = struct {
    /// The events that the answer held.
    count: u32 = 0,

    pub fn cut(state: Echo) Item {
        return if (state.count == 0) .{ .failed = .invalid_response } else .truncated;
    }

    pub fn take(state: *Echo, arena: Allocator, items: *std.ArrayList(Item), event: Event) DecodeError!?Item {
        state.count += 1;

        if (std.mem.eql(u8, event.name, "end")) return .finished;

        if (event.name.len != 0) try items.append(arena, .{ .delta = .{ .part = 0, .hidden = true, .text = event.name } });

        try items.append(arena, .{ .delta = .{ .part = 0, .hidden = false, .text = event.data } });

        return null;
    }
};

fn refuseNothing(arena: Allocator, status: u16, body: []const u8) effects.Item.Fault {
    _ = arena;
    _ = status;
    _ = body;

    return .invalid_response;
}

const stream = ": a comment\n" ++
    "event: message_start\n" ++
    "data: {\"type\":\"message_start\"}\n" ++
    "\n" ++
    "data: first\r\n" ++
    "data:second\r\n" ++
    "\r\n" ++
    "event: ping\r" ++
    "id: 7\r" ++
    "retry: 1000\r" ++
    "unknown: field\r" ++
    "data\r" ++
    "\r" ++
    "data:  two spaces\n" ++
    "\n";

test "a stream is read into its events, cut anywhere" {
    try check.expectItems(echo, &.{
        .{ .delta = .{ .part = 0, .hidden = true, .text = "message_start" } },
        .{ .delta = .{ .part = 0, .hidden = false, .text = "{\"type\":\"message_start\"}" } },
        .{ .delta = .{ .part = 0, .hidden = false, .text = "first\nsecond" } },
        .{ .delta = .{ .part = 0, .hidden = true, .text = "ping" } },
        .{ .delta = .{ .part = 0, .hidden = false, .text = "" } },
        .{ .delta = .{ .part = 0, .hidden = false, .text = " two spaces" } },
    }, stream);
}

test "an event without data is dropped, and its name with it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const events = try parse(arena.allocator(), "event: lost\n\n\n: only a comment\n\ndata: kept\n\n");

    try testing.expectEqual(1, events.len);
    try testing.expectEqualStrings("", events[0].name);
    try testing.expectEqualStrings("kept", events[0].data);
}

test "an event waits for the empty line that ends it, and for no byte after that" {
    const unfinished = [_][]const u8{ "", "data: a", "data: a\n", "data: a\r", "data: a\r\n", "data: a\ndata: b\n" };

    for (unfinished) |text| try testing.expectEqual(0, (try frame(.start, text)).done);

    // A carriage return ends the empty line, whether a line feed follows
    // it or the stream ends there.
    const finished = [_][]const u8{ "data: a\n\n", "data: a\n\r", "data: a\r\r", "data: a\r\n\r", "\n", "\r" };

    for (finished) |text| try testing.expectEqual(text.len, (try frame(.start, text)).done);

    try testing.expectEqual(9, (try frame(.start, "data: a\n\ndata: b\n")).done);
    try testing.expectEqual(10, (try frame(.start, "data: a\r\n\r\ndata: b")).done);
}

test "a scan goes on where the chunk before it stopped" {
    const texts = [_][]const u8{
        stream,
        "data: a\r\n\r\ndata: b\r\n\r\n",
        "\xef\xbb\xbfdata: a\n\n",
        "\xef\xbb\xbf\n\ndata: a\r\r",
        "\xef\xbbdata: a\n\n\xef\xbb\xbf\n\n",
        "\r\r\n\n\r\n",
    };

    for (texts) |text| {
        const whole = try frame(.start, text);

        for (0..text.len + 1) |cut| {
            const head = try frame(.start, text[0..cut]);
            const tail = try frame(head.scan, text[cut..]);

            try testing.expectEqual(whole.scan, tail.scan);
            try testing.expectEqual(whole.done, if (tail.done != 0) cut + tail.done else head.done);
        }
    }

    try testing.expectError(error.Malformed, frame(@fromBackingInt(99), "data: a\n\n"));
}

test "the mark that may begin a stream is passed over, and a part of it is text" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    try check.expectItems(echo, &.{
        .{ .delta = .{ .part = 0, .hidden = false, .text = "a" } },
        .{ .delta = .{ .part = 0, .hidden = false, .text = "b" } },
    }, "\xef\xbb\xbfdata: a\n\ndata: b\n\n");

    // The field of the first line is not `data` then, and a mark anywhere
    // but at the start is text too.
    const partial = try check.read(arena.allocator(), echo, &.{"\xef\xbbdata: a\n\ndata: \xef\xbb\xbfb\n\n"});

    try testing.expectEqual(1, partial.len);
    try testing.expectEqualStrings("\xef\xbb\xbfb", partial[0].delta.text);
}

test "a stream that ends its lines with a carriage return alone loses no event" {
    try check.expectItems(echo, &.{
        .{ .delta = .{ .part = 0, .hidden = false, .text = "a" } },
        .{ .delta = .{ .part = 0, .hidden = false, .text = "b" } },
    }, "data: a\r\rdata: b\r\r");
}

test "nothing is read after the event that ends an answer" {
    try check.expectItems(echo, &.{
        .{ .delta = .{ .part = 0, .hidden = false, .text = "a" } },
        .finished,
    }, "data: a\n\nevent: end\ndata: x\n\ndata: b\n\ndata: c\n\n");
}

test "the end of a stream ends an answer by what the format remembers, and drops an event it cut short" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const none = try check.readAll(arena.allocator(), echo, &.{"data: a\n"});

    try testing.expectEqual(1, none.len);
    try testing.expectEqual(.invalid_response, none[0].failed.category);

    const some = try check.readAll(arena.allocator(), echo, &.{ "data: a\n\ndata: ", "b\n" });

    try testing.expectEqual(2, some.len);
    try testing.expectEqualStrings("a", some[0].delta.text);
    try testing.expectEqual(.truncated, some[1]);

    try testing.expectError(error.Malformed, echo.end(arena.allocator(), "not a state"));
}

test "what a reader carries is its own, and anything else is not it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    try testing.expectError(error.Malformed, echo.decode(arena.allocator(), "not a state", "data: a\n\n"));
    try testing.expectError(error.Malformed, echo.decode(arena.allocator(), "[]", "data: a\n\n"));
}

test "an event whose values nest too deep or are too many is malformed, however short it is" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const open: [max_depth + 1]u8 = @splat('[');
    const close: [max_depth + 1]u8 = @splat(']');

    // As many as an event may hold beside the list that they are in.
    const numbers: [max_values - 1][2]u8 = @splat("0,".*);
    const flat: []const u8 = @ptrCast(&numbers);

    try check.expectMalformed(echo, &.{
        "data: " ++ open ++ close ++ "\n\n",
        // It is refused before its end, which may never come.
        "data: " ++ open ++ "\n\n",
        try std.mem.concat(arena.allocator(), u8, &.{ "data: [", flat, "0]\n\n" }),
    });

    // A text is one value, whatever it escapes.
    const escaped: [max_values][2]u8 = @splat("\\n".*);
    const text: []const u8 = @ptrCast(&escaped);

    const within = [_][]const u8{
        open[1..] ++ close[1..],
        try std.mem.concat(arena.allocator(), u8, &.{ "[", flat[0 .. flat.len - 1], "]" }),
        try std.mem.concat(arena.allocator(), u8, &.{ "[\"", text, "\"]" }),
        // What is no JSON is left to the format.
        "}" ++ open,
    };

    for (within) |data| {
        const stream_text = try std.mem.concat(arena.allocator(), u8, &.{ "data: ", data, "\n\n" });
        const items = try check.read(arena.allocator(), echo, &.{stream_text});

        try testing.expectEqual(1, items.len);
        try testing.expectEqualStrings(data, items[0].delta.text);
    }
}

test "reading arbitrary bytes does not crash, and a cut does not change the events" {
    try testing.fuzz(echo, check.fuzz, .{ .corpus = &.{check.seed(stream, stream.len / 3)} });
}
