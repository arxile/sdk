// SPDX-License-Identifier: MPL-2.0

//! The event stream of the HTML Standard, section "Server-sent events", in
//! which providers frame a streamed answer. The `id` and `retry` fields
//! serve a reconnection, and a call is never resumed, so both are dropped.

const std = @import("std");
const effects = @import("effects");

const Allocator = std.mem.Allocator;
const DecodeError = effects.format.DecodeError;
const Item = effects.Item;

pub const Event = struct {
    /// The `event` field; empty when the event has none.
    name: []const u8,
    /// The `data` fields, joined by line feeds.
    data: []const u8,
};

pub const Parsed = struct {
    events: []const Event,
    /// The end of the text that does not yet form an event. The caller
    /// passes it back in front of what the stream brings next.
    pending: []const u8,
};

/// The byte order mark that may begin a stream.
const mark = "\xef\xbb\xbf";

/// The text of a stream from its first byte without the mark that may
/// begin it, or null while the text is too short to tell.
pub fn begin(text: []const u8) ?[]const u8 {
    if (text.len < mark.len and std.mem.startsWith(u8, mark, text)) return null;

    return std.mem.cutPrefix(u8, text, mark) orelse text;
}

/// Reads the events that `text` holds whole. The events live in `text` and
/// in `arena`.
pub fn parse(arena: Allocator, text: []const u8) Allocator.Error!Parsed {
    var events: std.ArrayList(Event) = .empty;
    var lines: Lines = .{ .rest = text };
    var pending = text;
    var name: []const u8 = "";
    var data: Data = .{};

    while (lines.next()) |line| {
        // An empty line ends an event, and one without data is dropped.
        if (line.len == 0) {
            if (data.text()) |joined| try events.append(arena, .{ .name = name, .data = joined });

            pending = lines.rest;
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

    return .{ .events = events.items, .pending = pending };
}

/// A stream that a wire format reads chunk by chunk. Between two chunks the
/// format carries its own `State`, which begins as `.{}`, written as a line
/// of JSON in front of the end of the stream that does not yet form an
/// event.
pub fn Carried(comptime State: type) type {
    return struct {
        state: State,
        /// The events that the chunk completed.
        events: []const Event,
        /// The stream has passed the mark that may begin it.
        began: bool,
        rest: []const u8,

        const Stream = @This();
        const Kept = struct { began: bool = false, state: State = .{} };

        /// Takes the next chunk after what `close` returned for the one
        /// before it. The result lives in `arena`.
        pub fn open(arena: Allocator, pending: []const u8, chunk: []const u8) DecodeError!Stream {
            const line, const tail = std.mem.cutScalar(u8, pending, '\n') orelse .{ "", pending };

            const kept: Kept = if (pending.len == 0) .{} else try json(Kept, arena, line, .{});

            // The copy keeps the result out of the memory of the caller.
            const text = try std.mem.concat(arena, u8, &.{ tail, chunk });

            const unmarked = if (kept.began) text else begin(text) orelse
                return .{ .state = kept.state, .events = &.{}, .began = false, .rest = text };

            const parsed = try parse(arena, unmarked);

            return .{ .state = kept.state, .events = parsed.events, .began = true, .rest = parsed.pending };
        }

        /// What the format carries to the next chunk.
        pub fn close(carried: Stream, arena: Allocator) Allocator.Error![]const u8 {
            var written: std.Io.Writer.Allocating = .init(arena);
            const writer = &written.writer;
            const kept: Kept = .{ .began = carried.began, .state = carried.state };

            // The writer fails only when its allocator does.
            std.json.Stringify.value(kept, .{}, writer) catch return error.OutOfMemory;
            writer.writeByte('\n') catch return error.OutOfMemory;
            writer.writeAll(carried.rest) catch return error.OutOfMemory;

            return writer.buffered();
        }
    };
}

/// The decoder of a format whose answer is an event stream. `State` is what
/// the format remembers of an answer from event to event; it begins as
/// `.{}` and has a method
/// `take(*State, Allocator, *std.ArrayList(Item), Event) DecodeError!?Item`,
/// which adds what an event tells to the items and returns the item that
/// ends the answer, when the event ends it. What follows that end tells
/// nothing, and the format is not asked about it.
pub fn Reader(comptime State: type) type {
    return struct {
        const Kept = struct { ended: bool = false, state: State = .{} };

        pub fn decode(arena: Allocator, pending: []const u8, chunk: []const u8) DecodeError!effects.format.Decoded {
            var carried: Carried(Kept) = try .open(arena, pending, chunk);
            var items: std.ArrayList(Item) = .empty;

            const kept = &carried.state;

            for (carried.events) |event| {
                if (kept.ended) break;

                const last = try kept.state.take(arena, &items, event) orelse continue;

                try items.append(arena, last);

                kept.ended = true;
            }

            return .{ .items = items.items, .pending = try carried.close(arena) };
        }
    };
}

/// How the formats read what a provider wrote: a field they do not know
/// is one the provider added since.
pub const lenient: std.json.ParseOptions = .{ .ignore_unknown_fields = true };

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

const Field = enum { event, data, id, retry };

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
        const end = std.mem.findAny(u8, rest, "\r\n") orelse return null;

        var after = end + 1;

        if (rest[end] == '\r') {
            // A line feed may follow in what the stream brings next, and
            // the two end one line.
            if (after == rest.len) return null;

            if (rest[after] == '\n') after += 1;
        }

        lines.rest = rest[after..];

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

        try data.joined.ensureUnusedCapacity(arena, 1 + line.len);

        data.joined.appendAssumeCapacity('\n');
        data.joined.appendSliceAssumeCapacity(line);
    }

    /// Null for an event without a `data` field.
    fn text(data: *const Data) ?[]const u8 {
        const first = data.first orelse return null;

        return if (data.joined.items.len == 0) first else data.joined.items;
    }
};

const testing = std.testing;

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

fn expectStream(events: []const Event) !void {
    try testing.expectEqual(@as(usize, 4), events.len);
    try testing.expectEqualStrings("message_start", events[0].name);
    try testing.expectEqualStrings("{\"type\":\"message_start\"}", events[0].data);
    try testing.expectEqualStrings("", events[1].name);
    try testing.expectEqualStrings("first\nsecond", events[1].data);
    try testing.expectEqualStrings("ping", events[2].name);
    try testing.expectEqualStrings("", events[2].data);
    try testing.expectEqualStrings("", events[3].name);
    try testing.expectEqualStrings(" two spaces", events[3].data);
}

test "a stream is read into its events" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const parsed = try parse(arena.allocator(), stream);

    try expectStream(parsed.events);
    try testing.expectEqual(@as(usize, 0), parsed.pending.len);
}

test "a stream cut anywhere is read into the same events" {
    for (0..stream.len + 1) |cut| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();

        const head = try parse(arena.allocator(), stream[0..cut]);
        const rest = try std.mem.concat(arena.allocator(), u8, &.{ head.pending, stream[cut..] });
        const tail = try parse(arena.allocator(), rest);
        const events = try std.mem.concat(arena.allocator(), Event, &.{ head.events, tail.events });

        try expectStream(events);
        try testing.expectEqual(@as(usize, 0), tail.pending.len);
    }
}

test "an event without data is dropped, and its name with it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const parsed = try parse(arena.allocator(), "event: lost\n\n\n: only a comment\n\ndata: kept\n\n");

    try testing.expectEqual(@as(usize, 1), parsed.events.len);
    try testing.expectEqualStrings("", parsed.events[0].name);
    try testing.expectEqualStrings("kept", parsed.events[0].data);
}

test "an event waits for the empty line that ends it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const unfinished = [_][]const u8{
        "data: a",
        "data: a\n",
        "data: a\ndata: b\n",
        // The carriage return may be half of the end of the line before it.
        "data: a\n\r",
    };

    for (unfinished) |text| {
        const parsed = try parse(arena.allocator(), text);

        try testing.expectEqual(@as(usize, 0), parsed.events.len);
        try testing.expectEqualStrings(text, parsed.pending);
    }
}

test "the mark that may begin a stream is passed over once it is whole" {
    try testing.expectEqual(null, begin(""));
    try testing.expectEqual(null, begin("\xef"));
    try testing.expectEqual(null, begin("\xef\xbb"));
    try testing.expectEqualStrings("data: a\n", begin("\xef\xbb\xbfdata: a\n").?);
    try testing.expectEqualStrings("", begin("\xef\xbb\xbf").?);
    try testing.expectEqualStrings("d", begin("d").?);
    try testing.expectEqualStrings("\xefd", begin("\xefd").?);
}

test "reading arbitrary bytes does not crash, and a cut does not change the events" {
    try testing.fuzz({}, fuzzParse, .{ .corpus = &.{effects.format.check.seed(stream, stream.len / 3)} });
}

fn fuzzParse(context: void, smith: *testing.Smith) !void {
    _ = context;

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var bytes: [512]u8 = undefined;

    const len = smith.slice(&bytes);
    const cut = smith.valueRangeAtMost(u32, 0, len);
    const whole = try parse(arena.allocator(), bytes[0..len]);
    const head = try parse(arena.allocator(), bytes[0..cut]);
    const rest = try std.mem.concat(arena.allocator(), u8, &.{ head.pending, bytes[cut..len] });
    const tail = try parse(arena.allocator(), rest);

    try testing.expectEqual(whole.events.len, head.events.len + tail.events.len);
    try testing.expectEqualStrings(whole.pending, tail.pending);

    for (whole.events, 0..) |event, index| {
        const other = if (index < head.events.len) head.events[index] else tail.events[index - head.events.len];

        try testing.expectEqualStrings(event.name, other.name);
        try testing.expectEqualStrings(event.data, other.data);
    }
}
