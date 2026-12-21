// SPDX-License-Identifier: MPL-2.0

//! The scripted wire format, which stands where the format of a provider
//! will. A call carries the speaker and the transcript as one JSON value.
//! The answer is lines of JSON, one item to a line, each written as the
//! union it is: `{"delta":{"part":0,"hidden":false,"text":"Hello."}}`,
//! `{"input":12}`, `{"finished":{}}`, `{"failed":"refused"}`.

const std = @import("std");
const effects = @import("effects");

const Allocator = std.mem.Allocator;
const DecodeError = effects.format.DecodeError;
const Decoded = effects.format.Decoded;

pub const format: effects.format.Format = .{ .measure = measure, .encode = encode, .decode = decode };

/// The bytes of text a token stands for. The format has no tokenizer, so
/// its count is an estimate.
const token_len = 4;

fn measure(turn: effects.Request.Turn) effects.format.Cost {
    var len: usize = 0;

    for (turn.parts) |part| {
        switch (part.content) {
            .text => |text| len += text.len,
        }
    }

    const tokens = len / token_len + @intFromBool(len % token_len != 0);

    // A text too long for the count takes more than any window holds.
    return .{ .tokens = std.math.cast(u32, tokens) orelse std.math.maxInt(u32), .exact = false };
}

/// The generation is left out: it names the call to the runtime layer, and
/// a provider knows nothing of it.
fn encode(arena: Allocator, request: effects.Request.Generate) Allocator.Error![]const u8 {
    return std.json.Stringify.valueAlloc(arena, .{
        .speaker = request.speaker,
        .transcript = request.transcript,
    }, .{});
}

fn decode(arena: Allocator, pending: []const u8, chunk: []const u8) DecodeError!Decoded {
    // The copy keeps the result out of the memory of the caller.
    const text = try std.mem.concat(arena, u8, &.{ pending, chunk });

    var items: std.ArrayList(effects.Item) = .empty;
    var rest: []const u8 = text;

    while (std.mem.findScalar(u8, rest, '\n')) |end| {
        const item = std.json.parseFromSliceLeaky(effects.Item, arena, rest[0..end], .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Malformed,
        };

        try items.append(arena, item);

        rest = rest[end + 1 ..];
    }

    return .{ .items = items.items, .pending = rest };
}

const testing = std.testing;

const answer =
    \\{"delta":{"part":0,"hidden":true,"text":"She is early."}}
    \\{"delta":{"part":1,"hidden":false,"text":"Good \"morning\"."}}
    \\{"failed":"rate_limited"}
    \\{"finished":{}}
    \\
;

fn expectAnswer(items: []const effects.Item) !void {
    try testing.expectEqual(@as(usize, 4), items.len);
    try testing.expectEqual(@as(u32, 0), items[0].delta.part);
    try testing.expect(items[0].delta.hidden);
    try testing.expectEqualStrings("She is early.", items[0].delta.text);
    try testing.expectEqual(@as(u32, 1), items[1].delta.part);
    try testing.expect(!items[1].delta.hidden);
    try testing.expectEqualStrings("Good \"morning\".", items[1].delta.text);
    try testing.expectEqual(.rate_limited, items[2].failed);
    try testing.expectEqual(.finished, std.meta.activeTag(items[3]));
}

test "a call carries the speaker and the transcript" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const body = try format.encode(arena.allocator(), .{
        .generation = .{ .bytes = @splat(0x9e) },
        .speaker = .{ .bytes = @splat(0xb0) },
        .transcript = &.{.{
            .author = .{ .bytes = @splat(0xa1) },
            .name = "Ann",
            .parts = &.{.{ .visibility = .all, .content = .{ .text = "Hello." } }},
        }},
    });

    try testing.expectEqualStrings(
        "{\"speaker\":\"b0b0b0b0-b0b0-b0b0-b0b0-b0b0b0b0b0b0\",\"transcript\":[{" ++
            "\"author\":\"a1a1a1a1-a1a1-a1a1-a1a1-a1a1a1a1a1a1\",\"name\":\"Ann\"," ++
            "\"parts\":[{\"visibility\":{\"all\":{}},\"content\":{\"text\":\"Hello.\"}}]}]}",
        body,
    );
}

test "a turn costs a token to every four bytes of its text" {
    const none: effects.Request.Turn = .{ .author = .{ .bytes = @splat(0xa1) }, .name = "Ann", .parts = &.{} };

    const two: effects.Request.Turn = .{ .author = .{ .bytes = @splat(0xa1) }, .name = "Ann", .parts = &.{
        .{ .visibility = .all, .content = .{ .text = "Hell" } },
        .{ .visibility = .all, .content = .{ .text = "o" } },
    } };

    try testing.expectEqual(effects.format.Cost{ .tokens = 0, .exact = false }, format.measure(none));
    try testing.expectEqual(effects.format.Cost{ .tokens = 2, .exact = false }, format.measure(two));
}

test "an answer decodes into its items" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const decoded = try format.decode(arena.allocator(), "", answer);

    try expectAnswer(decoded.items);
    try testing.expectEqual(@as(usize, 0), decoded.pending.len);
}

test "an answer may say what the provider took for its request" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const decoded = try format.decode(arena.allocator(), "", "{\"input\":12}\n{\"finished\":{}}\n");

    try testing.expectEqual(@as(usize, 2), decoded.items.len);
    try testing.expectEqual(@as(u64, 12), decoded.items[0].input);
    try testing.expectError(error.Malformed, format.decode(arena.allocator(), "", "{\"input\":-1}\n"));
}

test "an answer cut anywhere decodes into the same items" {
    for (0..answer.len + 1) |cut| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();

        const head = try format.decode(arena.allocator(), "", answer[0..cut]);
        const tail = try format.decode(arena.allocator(), head.pending, answer[cut..]);
        const items = try std.mem.concat(arena.allocator(), effects.Item, &.{ head.items, tail.items });

        try expectAnswer(items);
        try testing.expectEqual(@as(usize, 0), tail.pending.len);
    }
}

test "a line that is not an item is malformed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const malformed = [_][]const u8{
        "\n",
        "not JSON\n",
        "{\"delta\":{\"part\":0,\"hidden\":false}}\n",
        "{\"delta\":{\"part\":-1,\"hidden\":false,\"text\":\"a\"}}\n",
        "{\"failed\":\"tired\"}\n",
        "{\"stopped\":{}}\n",
        "{\"finished\":{}} {\"finished\":{}}\n",
    };

    for (malformed) |line| {
        try testing.expectError(error.Malformed, format.decode(arena.allocator(), "", line));
    }
}

test "a line without its end waits for the rest" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const decoded = try format.decode(arena.allocator(), "", "not JSON");

    try testing.expectEqual(@as(usize, 0), decoded.items.len);
    try testing.expectEqualStrings("not JSON", decoded.pending);
}

test "decoding arbitrary bytes does not crash" {
    // Random bytes seldom pass for JSON, so the search starts from an answer.
    try testing.fuzz({}, fuzzDecode, .{ .corpus = &.{answer} });
}

fn fuzzDecode(context: void, smith: *testing.Smith) !void {
    _ = context;

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var bytes: [512]u8 = undefined;

    const len = smith.slice(&bytes);
    const cut = smith.valueRangeAtMost(u32, 0, len);
    const head = format.decode(arena.allocator(), "", bytes[0..cut]) catch return;

    _ = format.decode(arena.allocator(), head.pending, bytes[cut..len]) catch return;
}
