// SPDX-License-Identifier: MPL-2.0

//! The wire format of the Anthropic Messages API. A request is the body of
//! `POST /v1/messages`, and its answer is an event stream whose events say
//! their kind in the `type` of their data.

const std = @import("std");
const effects = @import("effects");

const sse = @import("../sse.zig");
const status_zig = @import("../status.zig");
const transcript = @import("../transcript.zig");

const Allocator = std.mem.Allocator;
const Call = effects.format.Call;
const Category = effects.Category;
const Cost = effects.format.Cost;
const DecodeError = effects.format.DecodeError;
const Decoded = effects.format.Decoded;
const Item = effects.Item;

pub const format: effects.format.Format = .{
    .measure = measure,
    .encode = encode,
    .decode = decode,
    .refuse = refuse,
};

const headers = [_]effects.format.Header{
    .{ .name = "anthropic-version", .value = "2026-10-21" },
    .{ .name = "content-type", .value = "application/json" },
};

/// The bytes of text a token stands for. The tokenizer of the provider is
/// not public, so the count is an estimate, and it leans high: a count
/// below what the provider takes cuts a history too late.
const token_len = 3;

/// The tokens a message takes beside its text.
const message_cost = 4;

fn measure(speaker: effects.ParticipantId, turn: effects.Request.Turn) Cost {
    const len = transcript.textLen(speaker, turn);

    // A turn of which the call carries nothing forms no message.
    if (len == 0) return .{ .tokens = 0, .exact = false };

    return .{ .tokens = transcript.estimate(len, token_len) +| message_cost, .exact = false };
}

const Body = struct {
    model: []const u8,
    max_tokens: u32,
    stream: bool = true,
    messages: []const Message,

    const Message = struct {
        role: Role,
        content: []const Block,
    };

    const Role = enum { user, assistant };

    const Block = struct {
        type: enum { text } = .text,
        text: []const u8,
    };
};

fn encode(arena: Allocator, target: effects.format.Target, request: effects.Request.Generate) Allocator.Error!Call {
    const turns = try transcript.messages(arena, target.prefill, request);
    const messages = try arena.alloc(Body.Message, turns.len);

    for (turns, messages) |turn, *message| {
        const content = try arena.alloc(Body.Block, turn.texts.len);

        for (turn.texts, content) |text, *block| block.* = .{ .text = text };

        message.* = .{
            .role = switch (turn.role) {
                .speaker => .assistant,
                .other => .user,
            },
            .content = content,
        };
    }

    const body = try std.json.Stringify.valueAlloc(arena, Body{
        .model = target.model,
        .max_tokens = request.reply,
        .messages = messages,
    }, .{});

    return .{
        .path = "/v1/messages",
        .headers = &headers,
        .key = .{ .header = "x-api-key" },
        .body = body,
    };
}

/// What the format remembers of an answer from chunk to chunk.
const State = struct {
    /// The parts opened so far.
    parts: u32 = 0,
    /// Whether the last of them is hidden. Text of the other kind opens
    /// the next part, so consecutive blocks of one kind are one part.
    hidden: bool = false,
    /// Why the answer stops, which it says before the event that ends it.
    stop: Stop = .none,
    /// The answer has ended, and what follows it tells nothing.
    ended: bool = false,
};

const Stop = enum {
    none,
    end_turn,
    stop_sequence,
    max_tokens,
    refusal,
    model_context_window_exceeded,
    tool_use,
    pause_turn,
    unknown,

    fn item(stop: Stop) Item {
        return switch (stop) {
            .end_turn, .stop_sequence => .finished,
            .max_tokens => .truncated,
            .refusal => .{ .failed = .refused },
            .model_context_window_exceeded => .{ .failed = .context_overflow },
            // A request holds no tool, and an answer names its reason.
            .none, .tool_use, .pause_turn, .unknown => .{ .failed = .invalid_response },
        };
    }
};

/// The events of an answer. One that the format does not know tells it
/// nothing, since the provider adds kinds without a new version.
const Kind = enum {
    message_start,
    content_block_start,
    content_block_delta,
    content_block_stop,
    message_delta,
    message_stop,
    ping,
    @"error",
};

/// The kinds of text in an answer: a block as it starts, and what a delta
/// adds to it. A signature, a redacted thought, and the input of a tool
/// are none of them.
const Piece = struct {
    type: []const u8 = "",
    text: ?[]const u8 = null,
    thinking: ?[]const u8 = null,

    const Type = enum { text, text_delta, thinking, thinking_delta };
};

const Usage = struct {
    input_tokens: ?u64 = null,
    cache_creation_input_tokens: ?u64 = null,
    cache_read_input_tokens: ?u64 = null,

    /// The input a request held is what the provider read anew, wrote to
    /// its cache, and read from it.
    fn input(usage: Usage) u64 {
        return (usage.input_tokens orelse 0) +|
            (usage.cache_creation_input_tokens orelse 0) +|
            (usage.cache_read_input_tokens orelse 0);
    }
};

const Fault = struct {
    type: []const u8 = "",

    const Type = enum {
        invalid_request_error,
        authentication_error,
        billing_error,
        permission_error,
        not_found_error,
        conflict_error,
        request_too_large,
        rate_limit_error,
        api_error,
        timeout_error,
        overloaded_error,
    };

    /// Null for a type the format does not know.
    fn category(fault: Fault) ?Category {
        return switch (std.meta.stringToEnum(Type, fault.type) orelse return null) {
            .invalid_request_error, .not_found_error, .conflict_error, .request_too_large => .invalid_request,
            .authentication_error, .billing_error, .permission_error => .auth,
            .rate_limit_error => .rate_limited,
            .api_error, .timeout_error, .overloaded_error => .unavailable,
        };
    }
};

const lenient: std.json.ParseOptions = .{ .ignore_unknown_fields = true };

fn decode(arena: Allocator, pending: []const u8, chunk: []const u8) DecodeError!Decoded {
    var stream: sse.Carried(State) = try .open(arena, pending, chunk);
    var items: std.ArrayList(Item) = .empty;

    for (stream.events) |event| try take(arena, &stream.state, &items, event.data);

    return .{ .items = items.items, .pending = try stream.close(arena) };
}

fn take(arena: Allocator, state: *State, items: *std.ArrayList(Item), data: []const u8) DecodeError!void {
    if (state.ended) return;

    const head = try sse.json(struct { type: []const u8 }, arena, data, lenient);

    switch (std.meta.stringToEnum(Kind, head.type) orelse return) {
        .message_start => {
            const event = try sse.json(struct { message: struct { usage: Usage = .{} } }, arena, data, lenient);
            const input = event.message.usage.input();

            // A provider that does not count says zero, which is no report.
            if (input != 0) try items.append(arena, .{ .input = input });
        },
        .content_block_start => {
            const event = try sse.json(struct { content_block: Piece }, arena, data, lenient);

            try add(arena, state, items, event.content_block);
        },
        .content_block_delta => {
            const event = try sse.json(struct { delta: Piece }, arena, data, lenient);

            try add(arena, state, items, event.delta);
        },
        .message_delta => {
            const event = try sse.json(struct { delta: struct { stop_reason: ?[]const u8 = null } }, arena, data, lenient);

            if (event.delta.stop_reason) |reason| state.stop = std.meta.stringToEnum(Stop, reason) orelse .unknown;
        },
        .message_stop => try end(arena, state, items, state.stop.item()),
        .@"error" => {
            const event = try sse.json(struct { @"error": Fault = .{} }, arena, data, lenient);

            // A fault in the middle of an answer is one of the provider,
            // whatever it calls it.
            try end(arena, state, items, .{ .failed = event.@"error".category() orelse .unavailable });
        },
        .content_block_stop, .ping => {},
    }
}

/// Adds the text of a piece to the part of its kind.
fn add(arena: Allocator, state: *State, items: *std.ArrayList(Item), piece: Piece) DecodeError!void {
    const hidden, const text = switch (std.meta.stringToEnum(Piece.Type, piece.type) orelse return) {
        .text, .text_delta => .{ false, piece.text orelse return },
        .thinking, .thinking_delta => .{ true, piece.thinking orelse return },
    };

    // A block starts with a text of nothing, and a delta is never empty.
    if (text.len == 0) return;

    if (state.parts == 0 or state.hidden != hidden) {
        state.parts = std.math.add(u32, state.parts, 1) catch return error.Malformed;
        state.hidden = hidden;
    }

    try items.append(arena, .{ .delta = .{ .part = state.parts - 1, .hidden = hidden, .text = text } });
}

fn end(arena: Allocator, state: *State, items: *std.ArrayList(Item), item: Item) Allocator.Error!void {
    try items.append(arena, item);

    state.ended = true;
}

fn refuse(arena: Allocator, status: u16, body: []const u8) Category {
    const refused = sse.json(struct { @"error": Fault = .{} }, arena, body, lenient) catch
        return status_zig.category(status);

    return refused.@"error".category() orelse status_zig.category(status);
}

const testing = std.testing;

const ann: effects.ParticipantId = .{ .bytes = @splat(0xa1) };
const bo: effects.ParticipantId = .{ .bytes = @splat(0xb0) };

fn said(author: effects.ParticipantId, comptime text: []const u8) effects.Request.Turn {
    return .{ .author = author, .name = "", .parts = &.{.{ .visibility = .all, .content = .{ .text = text } }} };
}

/// A turn of Bo that begins with a thought.
const thoughtful: effects.Request.Turn = .{ .author = bo, .name = "Bo", .parts = &.{
    .{ .visibility = .{ .only = &.{bo} }, .content = .{ .text = "She is early." } },
    .{ .visibility = .all, .content = .{ .text = "Good \"morning\"." } },
} };

fn asked(turns: []const effects.Request.Turn) effects.Request.Generate {
    return .{ .generation = .{ .bytes = @splat(0x9e) }, .speaker = bo, .reply = 512, .transcript = turns };
}

test "a request becomes the body of a call that names how its key travels" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const call = try format.encode(arena.allocator(), .{ .model = "claude-opus-5-5" }, asked(&.{
        said(ann, "Hello."),
        thoughtful,
        said(ann, "You are early."),
    }));

    try testing.expectEqualStrings("/v1/messages", call.path);
    try testing.expectEqualStrings("x-api-key", call.key.?.header);
    try testing.expectEqualStrings("", call.key.?.prefix);
    try testing.expectEqual(@as(usize, 2), call.headers.len);
    try testing.expectEqualStrings("anthropic-version", call.headers[0].name);
    try testing.expectEqualStrings("2026-10-21", call.headers[0].value);

    try testing.expectEqualStrings(
        "{\"model\":\"claude-opus-5-5\",\"max_tokens\":512,\"stream\":true,\"messages\":[" ++
            "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"Hello.\"}]}," ++
            "{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"Good \\\"morning\\\".\"}]}," ++
            "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"You are early.\"}]}]}",
        call.body,
    );
}

test "a request that ends with a reply of the speaker is closed, unless the endpoint continues a reply" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const turns = [_]effects.Request.Turn{ said(ann, "Hello."), said(bo, "Good mor") };
    const closed = try format.encode(arena.allocator(), .{ .model = "m" }, asked(&turns));
    const open = try format.encode(arena.allocator(), .{ .model = "m", .prefill = true }, asked(&turns));

    try testing.expect(std.mem.endsWith(u8, closed.body, "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"" ++
        transcript.closing ++ "\"}]}]}"));

    try testing.expect(std.mem.endsWith(u8, open.body, "{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"Good mor\"}]}]}"));
}

test "a turn costs its text at three bytes to a token and what a message takes, and no thought of its speaker" {
    try testing.expectEqual(Cost{ .tokens = 2 + message_cost, .exact = false }, format.measure(bo, said(ann, "Hello.")));
    try testing.expectEqual(Cost{ .tokens = 3 + message_cost, .exact = false }, format.measure(bo, said(ann, "Hello!!")));
    try testing.expectEqual(Cost{ .tokens = 5 + message_cost, .exact = false }, format.measure(bo, thoughtful));
    try testing.expectEqual(Cost{ .tokens = 0, .exact = false }, format.measure(bo, said(ann, "")));

    // To another speaker the thought was never shown, so the kernel never
    // passes it; a hidden part that it does pass was meant for the speaker.
    try testing.expectEqual(Cost{ .tokens = 10 + message_cost, .exact = false }, format.measure(ann, thoughtful));
}

/// An answer as the documentation of the provider writes one: a thought
/// with its signature, then the reply in two deltas.
const answer =
    \\event: message_start
    \\data: {"type":"message_start","message":{"id":"msg_1","type":"message","role":"assistant","content":[],"model":"claude-opus-5-5","stop_reason":null,"stop_sequence":null,"usage":{"input_tokens":25,"cache_creation_input_tokens":0,"cache_read_input_tokens":100,"output_tokens":1}}}
    \\
    \\event: content_block_start
    \\data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"","signature":""}}
    \\
    \\event: ping
    \\data: {"type": "ping"}
    \\
    \\event: content_block_delta
    \\data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"She is early."}}
    \\
    \\event: content_block_delta
    \\data: {"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"EqQBCgIYAhIM"}}
    \\
    \\event: content_block_stop
    \\data: {"type":"content_block_stop","index":0}
    \\
    \\event: content_block_start
    \\data: {"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}
    \\
    \\event: content_block_delta
    \\data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"Good "}}
    \\
    \\event: content_block_delta
    \\data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"\"morning\"."}}
    \\
    \\event: content_block_stop
    \\data: {"type":"content_block_stop","index":1}
    \\
    \\event: message_delta
    \\data: {"type":"message_delta","delta":{"stop_reason":"end_turn","stop_sequence":null},"usage":{"output_tokens":15}}
    \\
    \\event: message_stop
    \\data: {"type":"message_stop"}
    \\
    \\
;

fn expectAnswer(items: []const Item) !void {
    try testing.expectEqual(@as(usize, 5), items.len);
    try testing.expectEqual(@as(u64, 125), items[0].input);
    try testing.expectEqualDeep(Item{ .delta = .{ .part = 0, .hidden = true, .text = "She is early." } }, items[1]);
    try testing.expectEqualDeep(Item{ .delta = .{ .part = 1, .hidden = false, .text = "Good " } }, items[2]);
    try testing.expectEqualDeep(Item{ .delta = .{ .part = 1, .hidden = false, .text = "\"morning\"." } }, items[3]);
    try testing.expectEqual(.finished, std.meta.activeTag(items[4]));
}

test "an answer decodes into its items" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const decoded = try format.decode(arena.allocator(), "", answer);

    try expectAnswer(decoded.items);
}

test "an answer cut anywhere decodes into the same items" {
    for (0..answer.len + 1) |cut| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();

        const head = try format.decode(arena.allocator(), "", answer[0..cut]);
        const tail = try format.decode(arena.allocator(), head.pending, answer[cut..]);
        const items = try std.mem.concat(arena.allocator(), Item, &.{ head.items, tail.items });

        try expectAnswer(items);
    }
}

/// An answer of one delta that stops for `reason`, written as JSON.
fn stopping(comptime reason: []const u8) []const u8 {
    return "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"Good mor\"}}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":" ++ reason ++ "}}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
}

test "an answer ends as the reason of its stop says" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const cases = [_]struct { []const u8, Item }{
        .{ stopping("\"end_turn\""), .finished },
        .{ stopping("\"stop_sequence\""), .finished },
        .{ stopping("\"max_tokens\""), .truncated },
        .{ stopping("\"refusal\""), .{ .failed = .refused } },
        .{ stopping("\"model_context_window_exceeded\""), .{ .failed = .context_overflow } },
        .{ stopping("\"tool_use\""), .{ .failed = .invalid_response } },
        .{ stopping("\"pause_turn\""), .{ .failed = .invalid_response } },
        .{ stopping("\"a reason of tomorrow\""), .{ .failed = .invalid_response } },
        .{ stopping("null"), .{ .failed = .invalid_response } },
    };

    for (cases) |case| {
        const text, const expected = case;
        const decoded = try format.decode(arena.allocator(), "", text);

        try testing.expectEqual(@as(usize, 2), decoded.items.len);
        try testing.expectEqualStrings("Good mor", decoded.items[0].delta.text);
        try testing.expectEqualDeep(expected, decoded.items[1]);
    }
}

test "blocks of one kind are one part, and a block of another kind opens the next" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const decoded = try format.decode(arena.allocator(), "",
        \\data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":"One"}}
        \\
        \\data: {"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}
        \\
        \\data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":" two."}}
        \\
        \\data: {"type":"content_block_start","index":2,"content_block":{"type":"redacted_thinking","data":"EmwKAhgB"}}
        \\
        \\data: {"type":"content_block_delta","index":3,"delta":{"type":"thinking_delta","thinking":"Three?"}}
        \\
        \\data: {"type":"content_block_delta","index":4,"delta":{"type":"citations_delta","citation":{}}}
        \\
        \\data: {"type":"content_block_delta","index":4,"delta":{"type":"text_delta","text":"Three."}}
        \\
        \\
    );

    try testing.expectEqual(@as(usize, 4), decoded.items.len);
    try testing.expectEqualDeep(Item{ .delta = .{ .part = 0, .hidden = false, .text = "One" } }, decoded.items[0]);
    try testing.expectEqualDeep(Item{ .delta = .{ .part = 0, .hidden = false, .text = " two." } }, decoded.items[1]);
    try testing.expectEqualDeep(Item{ .delta = .{ .part = 1, .hidden = true, .text = "Three?" } }, decoded.items[2]);
    try testing.expectEqualDeep(Item{ .delta = .{ .part = 2, .hidden = false, .text = "Three." } }, decoded.items[3]);
}

test "an answer says its input once it counts any, and nothing after its end" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const silent = try format.decode(arena.allocator(), "",
        \\data: {"type":"message_start","message":{"usage":{"input_tokens":0,"cache_creation_input_tokens":null}}}
        \\
        \\data: {"type":"message_start","message":{}}
        \\
        \\data: {"type":"an event of tomorrow","delta":7}
        \\
        \\
    );

    try testing.expectEqual(@as(usize, 0), silent.items.len);

    const ended = try format.decode(arena.allocator(), "", comptime stopping("\"end_turn\"") ++ stopping("\"max_tokens\""));

    try testing.expectEqual(@as(usize, 2), ended.items.len);
    try testing.expectEqual(.finished, std.meta.activeTag(ended.items[1]));

    const late = try format.decode(arena.allocator(), ended.pending, comptime stopping("\"max_tokens\""));

    try testing.expectEqual(@as(usize, 0), late.items.len);
}

test "a fault ends an answer by its type, in the stream and in place of it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const cases = [_]struct { u16, []const u8, Category }{
        .{ 400, "invalid_request_error", .invalid_request },
        .{ 401, "authentication_error", .auth },
        .{ 402, "billing_error", .auth },
        .{ 403, "permission_error", .auth },
        .{ 404, "not_found_error", .invalid_request },
        .{ 409, "conflict_error", .invalid_request },
        .{ 413, "request_too_large", .invalid_request },
        .{ 429, "rate_limit_error", .rate_limited },
        .{ 500, "api_error", .unavailable },
        .{ 504, "timeout_error", .unavailable },
        .{ 529, "overloaded_error", .unavailable },
        // The type decides where the status says something else.
        .{ 500, "authentication_error", .auth },
    };

    for (cases) |case| {
        const status, const fault, const expected = case;

        const body = try std.fmt.allocPrint(
            arena.allocator(),
            "{{\"type\":\"error\",\"error\":{{\"type\":\"{s}\",\"message\":\"No.\"}},\"request_id\":\"req_1\"}}",
            .{fault},
        );

        const event = try std.mem.concat(arena.allocator(), u8, &.{ "event: error\ndata: ", body, "\n\n" });
        const decoded = try format.decode(arena.allocator(), "", event);

        try testing.expectEqual(expected, format.refuse(arena.allocator(), status, body));
        try testing.expectEqual(@as(usize, 1), decoded.items.len);
        try testing.expectEqual(expected, decoded.items[0].failed);
    }
}

test "a fault the format cannot read is told by the status, and in a stream is the provider's" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const bodies = [_][]const u8{
        "",
        "<html>Bad gateway</html>",
        "{\"error\":{\"type\":\"a fault of tomorrow\"}}",
        "{\"error\":\"no\"}",
        "{}",
    };

    for (bodies) |body| {
        try testing.expectEqual(Category.auth, format.refuse(arena.allocator(), 401, body));
        try testing.expectEqual(Category.unavailable, format.refuse(arena.allocator(), 502, body));
    }

    const decoded = try format.decode(arena.allocator(), "", "data: {\"type\":\"error\",\"error\":{\"type\":\"a fault of tomorrow\"}}\n\n");

    try testing.expectEqual(Category.unavailable, decoded.items[0].failed);
}

test "an event that is not what its type says is malformed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const malformed = [_][]const u8{
        "data: not JSON\n\n",
        "data: {}\n\n",
        "data: {\"type\":7}\n\n",
        "data: {\"type\":\"message_start\"}\n\n",
        "data: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":-1}}}\n\n",
        "data: {\"type\":\"content_block_delta\"}\n\n",
        "data: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":7}}\n\n",
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":7}}\n\n",
        "data: {\"type\":\"error\",\"error\":7}\n\n",
    };

    for (malformed) |text| {
        try testing.expectError(error.Malformed, format.decode(arena.allocator(), "", text));
    }

    // What the format carries is its own, and anything else is not it.
    try testing.expectError(error.Malformed, format.decode(arena.allocator(), "data: {}", "\n\n"));
    try testing.expectError(error.Malformed, format.decode(arena.allocator(), "{\"began\":7}\n", ""));
}

test "decoding arbitrary bytes does not crash" {
    try testing.fuzz({}, fuzzDecode, .{ .corpus = &.{answer} });
}

fn fuzzDecode(context: void, smith: *testing.Smith) !void {
    _ = context;

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var bytes: [1024]u8 = undefined;

    const len = smith.slice(&bytes);
    const cut = smith.valueRangeAtMost(u32, 0, len);
    const head = format.decode(arena.allocator(), "", bytes[0..cut]) catch return;

    _ = format.decode(arena.allocator(), head.pending, bytes[cut..len]) catch return;
    _ = format.refuse(arena.allocator(), 400, bytes[0..len]);
}
