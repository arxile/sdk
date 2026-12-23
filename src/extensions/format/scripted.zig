// SPDX-License-Identifier: MPL-2.0

//! The scripted wire format, which answers a call from a script and not
//! from a provider. A call carries the request as one JSON value, but for
//! the generation it is of and the phrases. The answer is lines of JSON, one
//! item to a line, each written as the union it is:
//! `{"delta":{"part":0,"hidden":false,"text":"Hello."}}`, `{"input":12}`,
//! `{"finished":{}}`, `{"truncated":{}}`,
//! `{"failed":{"category":"refused","message":"No."}}`, where the message
//! may be left out.

const std = @import("std");
const effects = @import("effects");

const Allocator = std.mem.Allocator;
const DecodeError = effects.format.DecodeError;
const Decoded = effects.format.Decoded;

pub const format: effects.format.Format = .{
    .name = "scripted",
    .measure = .{ .turn = measure, .text = measureText, .added = addsNothing },
    .encode = encode,
    .frame = frame,
    .decode = decode,
    .end = end,
    .refuse = refuse,
};

/// The bytes of text a token stands for. The format has no tokenizer, so
/// its count is an estimate.
const token_len: usize = 4;

/// A call carries every part of a turn, whoever speaks.
fn measure(speaker: effects.ParticipantId, turn: effects.Request.Turn) effects.format.Cost {
    _ = speaker;

    var len: usize = turn.label.len;

    for (turn.parts) |part| {
        switch (part.content) {
            .text => |text| len += text.len,
        }
    }

    return estimate(len);
}

fn measureText(text: []const u8) effects.format.Cost {
    return estimate(text.len);
}

fn estimate(len: usize) effects.format.Cost {
    // A text too long for the count takes more than any window holds.
    return .{ .tokens = std.math.lossyCast(u32, @divCeil(len, token_len)), .exact = false };
}

/// A call holds no words of the format, and none in their place.
fn addsNothing(phrases: effects.Phrases) effects.format.Cost {
    _ = phrases;

    return .nothing;
}

/// The generation is left out: it names the call to the runtime layer, and
/// a provider knows nothing of it. So are the phrases, the words of turns
/// that this format does not add. A script answers whatever model is asked,
/// so the target is left out as well.
fn encode(
    arena: Allocator,
    target: effects.format.Target,
    request: effects.Request.Generate,
) Allocator.Error!effects.format.Call {
    _ = target;

    const body = try std.json.Stringify.valueAlloc(arena, .{
        .speaker = request.speaker,
        .reply = request.reply,
        .head = request.head,
        .transcript = request.transcript,
        .tail = request.tail,
        .parameters = request.parameters,
    }, .{});

    return .{ .body = body };
}

/// A script refuses no call, so an answer that is no success is none of
/// its own.
fn refuse(arena: Allocator, status: u16, body: []const u8) effects.Item.Fault {
    _ = arena;
    _ = status;
    _ = body;

    return .invalid_response;
}

/// A frame is a line, and nothing is remembered from one line to the next.
fn frame(scan: effects.format.Scan, chunk: []const u8) error{Malformed}!effects.format.Framed {
    const last = std.mem.findScalarLast(u8, chunk, '\n') orelse return .{ .scan = scan, .done = 0 };

    return .{ .scan = scan, .done = last + 1 };
}

fn decode(arena: Allocator, state: []const u8, frames: []const u8) DecodeError!Decoded {
    var items: std.ArrayList(effects.Item) = .empty;
    var rest = frames;

    while (std.mem.cutScalar(u8, rest, '\n')) |cut| {
        const line, rest = cut;

        const item = std.json.parseFromSliceLeaky(effects.Item, arena, line, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Malformed,
        };

        try items.append(arena, item);

        // What follows the end of an answer is not read.
        if (item.ends()) break;
    }

    return .{ .items = items.items, .state = state };
}

/// A script says how its answer ends; one whose steps run out before
/// that was cut.
fn end(arena: Allocator, state: []const u8) DecodeError!effects.Item {
    _ = arena;
    _ = state;

    return .{ .failed = .invalid_response };
}

const testing = std.testing;

const answer =
    \\{"delta":{"part":0,"hidden":true,"text":"She is early."}}
    \\{"delta":{"part":1,"hidden":false,"text":"Good \"morning\"."}}
    \\{"input":12}
    \\{"finished":{}}
    \\
;

const answer_items = [_]effects.Item{
    .{ .delta = .{ .part = 0, .hidden = true, .text = "She is early." } },
    .{ .delta = .{ .part = 1, .hidden = false, .text = "Good \"morning\"." } },
    .{ .input = 12 },
    .finished,
};

test "a call carries the request but for the generation it is of and the phrases" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const call = try format.encode(arena.allocator(), .{}, .{
        .generation = .{ .bytes = @splat(0x9e) },
        .speaker = .{ .bytes = @splat(0xb0) },
        .reply = 512,
        .head = &.{.{ .role = .system, .text = "Tall." }},
        .transcript = &.{.{
            .node = .{ .bytes = @splat(0x0e) },
            .author = .{ .bytes = @splat(0xa1) },
            .name = "Ann",
            .label = "Ann: ",
            .parts = &.{.{ .visibility = .all, .content = .{ .text = "Hello." } }},
        }},
        .tail = &.{.{ .depth = 1, .role = .user, .text = "It rains." }},
        .parameters = .{ .top_k = 4 },
    });

    try testing.expectEqualStrings(
        "{\"speaker\":\"b0b0b0b0-b0b0-b0b0-b0b0-b0b0b0b0b0b0\",\"reply\":512," ++
            "\"head\":[{\"role\":\"system\",\"text\":\"Tall.\"}],\"transcript\":[{" ++
            "\"node\":\"0e0e0e0e-0e0e-0e0e-0e0e-0e0e0e0e0e0e\"," ++
            "\"author\":\"a1a1a1a1-a1a1-a1a1-a1a1-a1a1a1a1a1a1\",\"name\":\"Ann\",\"label\":\"Ann: \",\"incomplete\":false,\"resumes\":null," ++
            "\"parts\":[{\"visibility\":{\"all\":{}},\"content\":{\"text\":\"Hello.\"}}]}]," ++
            "\"tail\":[{\"depth\":1,\"role\":\"user\",\"text\":\"It rains.\"}]," ++
            "\"parameters\":{\"temperature\":null,\"top_p\":null,\"min_p\":null,\"frequency_penalty\":null,\"presence_penalty\":null," ++
            "\"repetition_penalty\":null,\"top_k\":4,\"seed\":null,\"stop\":[]}}",
        call.body,
    );

    try testing.expectEqualStrings("", call.path);
    try testing.expectEqual(null, call.key);
}

test "a turn costs a token to every four bytes of its text" {
    const none: effects.Request.Turn = .{ .node = .{ .bytes = @splat(0x0e) }, .author = .{ .bytes = @splat(0xa1) }, .name = "Ann", .parts = &.{} };

    var two = none;

    two.parts = &.{
        .{ .visibility = .all, .content = .{ .text = "Hell" } },
        .{ .visibility = .all, .content = .{ .text = "o" } },
    };

    try testing.expectEqual(effects.format.Cost{ .tokens = 0, .exact = false }, format.measure.turn(none.author, none));
    try testing.expectEqual(effects.format.Cost{ .tokens = 2, .exact = false }, format.measure.turn(two.author, two));
    try testing.expectEqual(effects.format.Cost{ .tokens = 2, .exact = false }, format.measure.text("Hello"));
    try testing.expectEqual(effects.format.Cost.nothing, format.measure.added(.{ .begin = "Hello" }));

    two.label = "Ann: ";

    try testing.expectEqual(effects.format.Cost{ .tokens = 3, .exact = false }, format.measure.turn(two.author, two));
}

test "an answer decodes into its items, cut anywhere" {
    try effects.format.check.expectItems(format, &answer_items, answer);
}

test "an answer may say that its reply was cut or how it failed, and nothing after that is read" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const cut = try format.decode(arena.allocator(), "", "{\"input\":12}\n{\"truncated\":{}}\nnot JSON\n");

    try testing.expectEqual(2, cut.items.len);
    try testing.expectEqual(12, cut.items[0].input);
    try testing.expectEqual(.truncated, cut.items[1]);

    const failed = try effects.format.check.read(arena.allocator(), format, &.{ "{\"failed\":{\"category\":\"rate_limited\"}}\n", "{\"finished\":{}}\n" });

    try testing.expectEqual(1, failed.len);
    try testing.expectEqualDeep(effects.Item{ .failed = .rate_limited }, failed[0]);

    const worded = try format.decode(arena.allocator(), "", "{\"failed\":{\"category\":\"refused\",\"message\":\"No.\"}}\n");

    try testing.expectEqualDeep(effects.Item{ .failed = .{ .category = .refused, .message = "No." } }, worded.items[0]);
    try testing.expectError(error.Malformed, format.decode(arena.allocator(), "", "{\"input\":-1}\n"));
}

test "a line that is not an item is malformed" {
    try effects.format.check.expectMalformed(format, &.{
        "\n",
        "not JSON\n",
        "{\"delta\":{\"part\":0,\"hidden\":false}}\n",
        "{\"delta\":{\"part\":-1,\"hidden\":false,\"text\":\"a\"}}\n",
        "{\"failed\":\"tired\"}\n",
        "{\"failed\":{\"category\":\"tired\"}}\n",
        "{\"failed\":{\"message\":\"No.\"}}\n",
        "{\"stopped\":{}}\n",
        "{\"finished\":{}} {\"finished\":{}}\n",
    });
}

test "a line without its end waits for the rest, and an answer that only stops was cut" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    try testing.expectEqual(0, (try format.frame(.start, "not JSON")).done);
    try testing.expectEqual(6, (try format.frame(.start, "{}\n{}\nnot JSON")).done);

    const stopped = try effects.format.check.readAll(arena.allocator(), format, &.{"{\"input\":12}\n{\"finished\":{}}"});

    try testing.expectEqual(2, stopped.len);
    try testing.expectEqual(.invalid_response, stopped[1].failed.category);
}

test "decoding arbitrary bytes does not crash, and a cut does not change the items" {
    // Random bytes seldom pass for JSON, so the search starts from an answer.
    try testing.fuzz(format, effects.format.check.fuzz, .{ .corpus = &.{effects.format.check.seed(answer, answer.len / 3)} });
}
