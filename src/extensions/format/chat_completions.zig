// SPDX-License-Identifier: MPL-2.0

//! The wire format of the OpenAI Chat Completions API, which the servers
//! of many providers and the local ones speak. A request is the body of
//! `POST /chat/completions` under the address of the endpoint, and its
//! answer is an event stream of chunks that ends with `[DONE]`.

const std = @import("std");
const effects = @import("effects");

const answer_zig = @import("../answer.zig");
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
    .{ .name = "content-type", .value = "application/json" },
};

/// The bytes of text a token stands for. The servers that speak the format
/// count with tokenizers of their own, so the count is an estimate, and it
/// leans high: a count below what a server takes cuts a history too late.
const token_len = 3;

/// The tokens a message takes beside its text.
const message_cost = 4;

/// What stands between the texts of one message, which the format writes
/// as one string.
const between = "\n\n";

fn measure(speaker: effects.ParticipantId, turn: effects.Request.Turn) Cost {
    return transcript.cost(speaker, turn, token_len, message_cost);
}

const Body = struct {
    model: []const u8,
    /// The limit of the reply under its current name, or else under the
    /// older one, for an endpoint that knows only that.
    max_completion_tokens: ?u32,
    max_tokens: ?u32,
    stream: bool = true,
    /// Asks for what the request took, which a chunk before the end tells.
    stream_options: struct { include_usage: bool = true } = .{},
    messages: []const Message,
};

/// A message as this API and the Responses API after it write one.
pub const Message = struct {
    role: enum { user, assistant },
    content: []const u8,
};

/// The messages of a request, each as one string of its texts. The result
/// lives in `arena`.
pub fn written(
    arena: Allocator,
    target: effects.format.Target,
    request: effects.Request.Generate,
) Allocator.Error![]const Message {
    const turns = try transcript.messages(arena, target.prefill, request);
    const messages = try arena.alloc(Message, turns.len);

    for (turns, messages) |turn, *message| {
        message.* = .{
            .role = switch (turn.role) {
                .speaker => .assistant,
                .other => .user,
            },
            .content = try std.mem.join(arena, between, turn.texts),
        };
    }

    return messages;
}

fn encode(arena: Allocator, target: effects.format.Target, request: effects.Request.Generate) Allocator.Error!Call {
    const body = try std.json.Stringify.valueAlloc(arena, Body{
        .model = target.model,
        .max_completion_tokens = if (target.max_tokens) null else request.reply,
        .max_tokens = if (target.max_tokens) request.reply else null,
        .messages = try written(arena, target, request),
    }, .{ .emit_null_optional_fields = false });

    return .{
        .path = "/chat/completions",
        .headers = &headers,
        .key = .{ .header = "authorization", .prefix = "Bearer " },
        .body = body,
    };
}

/// What the format remembers of an answer from chunk to chunk.
const State = struct {
    parts: answer_zig.Parts = .{},
    /// Why the answer stops, which a chunk says before the stream ends.
    stop: Stop = .none,
    /// The answer has ended, and what follows it tells nothing.
    ended: bool = false,
};

const Stop = enum {
    none,
    stop,
    length,
    content_filter,
    tool_calls,
    function_call,
    @"error",
    unknown,

    fn item(stop: Stop) Item {
        return switch (stop) {
            .stop => .finished,
            .length => .truncated,
            .content_filter => .{ .failed = .refused },
            .@"error" => .{ .failed = .unavailable },
            // A request holds no tool, and an answer names its reason.
            .none, .tool_calls, .function_call, .unknown => .{ .failed = .invalid_response },
        };
    }
};

/// The end of the stream, where a chunk would stand.
const done = "[DONE]";

const Chunk = struct {
    choices: []const Choice = &.{},
    usage: ?Usage = null,
    /// A fault in the middle of an answer, as some servers tell it.
    @"error": ?Fault = null,

    const Choice = struct {
        delta: Delta = .{},
        finish_reason: ?[]const u8 = null,
    };

    /// The servers do not agree on the name of a thought, and one of them
    /// may give either name another meaning, so both are read as any
    /// value and taken only as text.
    const Delta = struct {
        content: ?[]const u8 = null,
        reasoning_content: std.json.Value = .null,
        reasoning: std.json.Value = .null,
    };

    const Usage = struct {
        prompt_tokens: ?u64 = null,
    };
};

/// A fault as this API and the Responses API after it tell one.
pub const Fault = struct {
    type: ?[]const u8 = null,
    /// A name at some servers and the status of an HTTP answer at others.
    code: std.json.Value = .null,

    /// The names of a fault that say more than a status does, or that
    /// come where no status does, in the middle of an answer.
    const Name = enum {
        context_length_exceeded,
        exceed_context_size_error,
        insufficient_quota,
        credit_balance_exhausted,
        project_spend_limit_exceeded,
        rate_limit_exceeded,
        slow_down,
        server_error,
        server_is_overloaded,
        invalid_prompt,
        model_not_found,
    };

    /// Null for a fault that says nothing the format knows. A name comes
    /// before a status, since it says more.
    pub fn category(fault: Fault) ?Category {
        const code: ?[]const u8 = switch (fault.code) {
            .string => |name| name,
            else => null,
        };

        for ([_]?[]const u8{ code, fault.type }) |candidate| {
            const name = std.meta.stringToEnum(Name, candidate orelse continue) orelse continue;

            return switch (name) {
                .context_length_exceeded, .exceed_context_size_error => .context_overflow,
                // A balance that ran out withholds the account, where a
                // rate that was passed only asks to wait.
                .insufficient_quota, .credit_balance_exhausted, .project_spend_limit_exceeded => .auth,
                .rate_limit_exceeded, .slow_down => .rate_limited,
                .server_error, .server_is_overloaded => .unavailable,
                .invalid_prompt, .model_not_found => .invalid_request,
            };
        }

        return switch (fault.code) {
            .integer => |status| status_zig.category(std.math.cast(u16, status) orelse 0),
            else => null,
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

    if (std.mem.eql(u8, data, done)) return end(arena, state, items, state.stop.item());

    const chunk = try sse.json(Chunk, arena, data, lenient);

    // A fault in the middle of an answer is one of the provider, unless
    // it says otherwise.
    if (chunk.@"error") |fault| return end(arena, state, items, .{ .failed = fault.category() orelse .unavailable });

    if (chunk.usage) |usage| {
        // A server that does not count says zero, which is no report.
        if (usage.prompt_tokens) |input| if (input != 0) try items.append(arena, .{ .input = input });
    }

    // A request asks for one reply.
    if (chunk.choices.len == 0) return;

    const choice = chunk.choices[0];

    for ([_]std.json.Value{ choice.delta.reasoning_content, choice.delta.reasoning }) |thought| {
        switch (thought) {
            .string => |text| if (try state.parts.add(true, text)) |delta| try items.append(arena, delta),
            else => {},
        }
    }

    if (choice.delta.content) |text| {
        if (try state.parts.add(false, text)) |delta| try items.append(arena, delta);
    }

    if (choice.finish_reason) |reason| state.stop = std.meta.stringToEnum(Stop, reason) orelse .unknown;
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
    return .{
        .author = author,
        .name = "",
        .incomplete = false,
        .parts = &.{.{ .visibility = .all, .content = .{ .text = text } }},
    };
}

fn asked(turns: []const effects.Request.Turn) effects.Request.Generate {
    return .{ .generation = .{ .bytes = @splat(0x9e) }, .speaker = bo, .reply = 512, .transcript = turns };
}

test "a request becomes the body of a call that names how its key travels" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const turns = [_]effects.Request.Turn{
        said(ann, "Hello."),
        said(ann, "Are you \"there\"?"),
        said(bo, "Good morning."),
        said(ann, "You are early."),
    };

    const call = try format.encode(arena.allocator(), .{ .model = "a-model" }, asked(&turns));

    try testing.expectEqualStrings("/chat/completions", call.path);
    try testing.expectEqualStrings("authorization", call.key.?.header);
    try testing.expectEqualStrings("Bearer ", call.key.?.prefix);
    try testing.expectEqual(@as(usize, 1), call.headers.len);

    try testing.expectEqualStrings(
        "{\"model\":\"a-model\",\"max_completion_tokens\":512,\"stream\":true," ++
            "\"stream_options\":{\"include_usage\":true},\"messages\":[" ++
            "{\"role\":\"user\",\"content\":\"Hello.\\n\\nAre you \\\"there\\\"?\"}," ++
            "{\"role\":\"assistant\",\"content\":\"Good morning.\"}," ++
            "{\"role\":\"user\",\"content\":\"You are early.\"}]}",
        call.body,
    );

    // An endpoint that knows the limit only by its older name is given that.
    const older = try format.encode(arena.allocator(), .{ .model = "a-model", .max_tokens = true }, asked(&turns));

    try testing.expect(std.mem.startsWith(u8, older.body, "{\"model\":\"a-model\",\"max_tokens\":512,\"stream\":true,"));
}

test "a request that ends with a reply of the speaker is closed, unless the endpoint continues a reply" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const turns = [_]effects.Request.Turn{ said(ann, "Hello."), said(bo, "Good mor") };
    const closed = try format.encode(arena.allocator(), .{ .model = "m" }, asked(&turns));
    const open = try format.encode(arena.allocator(), .{ .model = "m", .prefill = true }, asked(&turns));

    try testing.expect(std.mem.endsWith(u8, closed.body, "{\"role\":\"user\",\"content\":\"" ++ transcript.closing ++ "\"}]}"));
    try testing.expect(std.mem.endsWith(u8, open.body, "{\"role\":\"assistant\",\"content\":\"Good mor\"}]}"));
}

/// An answer as a server writes one: a thought, the reply in two chunks,
/// the reason of its stop, what the request took, and the end.
const answer =
    \\data: {"id":"c1","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"role":"assistant","content":""},"finish_reason":null}],"usage":null}
    \\
    \\: a server may say that it is still at work
    \\
    \\data: {"id":"c1","choices":[{"index":0,"delta":{"reasoning_content":"She is early."},"finish_reason":null}],"usage":null}
    \\
    \\data: {"id":"c1","choices":[{"index":0,"delta":{"content":"Good "},"finish_reason":null}],"usage":null}
    \\
    \\data: {"id":"c1","choices":[{"index":0,"delta":{"content":"\"morning\"."},"finish_reason":null}],"usage":null}
    \\
    \\data: {"id":"c1","choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":null}
    \\
    \\data: {"id":"c1","choices":[],"usage":{"prompt_tokens":125,"completion_tokens":7,"total_tokens":132}}
    \\
    \\data: [DONE]
    \\
    \\
;

fn expectAnswer(items: []const Item) !void {
    try testing.expectEqual(@as(usize, 5), items.len);
    try testing.expectEqualDeep(Item{ .delta = .{ .part = 0, .hidden = true, .text = "She is early." } }, items[0]);
    try testing.expectEqualDeep(Item{ .delta = .{ .part = 1, .hidden = false, .text = "Good " } }, items[1]);
    try testing.expectEqualDeep(Item{ .delta = .{ .part = 1, .hidden = false, .text = "\"morning\"." } }, items[2]);
    try testing.expectEqual(@as(u64, 125), items[3].input);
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

/// An answer of one chunk that stops for `reason`, written as JSON.
fn stopping(comptime reason: []const u8) []const u8 {
    return "data: {\"choices\":[{\"delta\":{\"content\":\"Good mor\"},\"finish_reason\":" ++ reason ++ "}]}\n\n" ++
        "data: [DONE]\n\n";
}

test "an answer ends as the reason of its stop says" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const cases = [_]struct { []const u8, Item }{
        .{ stopping("\"stop\""), .finished },
        .{ stopping("\"length\""), .truncated },
        .{ stopping("\"content_filter\""), .{ .failed = .refused } },
        .{ stopping("\"tool_calls\""), .{ .failed = .invalid_response } },
        .{ stopping("\"function_call\""), .{ .failed = .invalid_response } },
        .{ stopping("\"error\""), .{ .failed = .unavailable } },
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

test "a thought is read under either of its names, and only as text" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const decoded = try format.decode(arena.allocator(), "",
        \\data: {"choices":[{"delta":{"reasoning":"One"}}]}
        \\
        \\data: {"choices":[{"delta":{"reasoning_content":" two.","content":null}}]}
        \\
        \\data: {"choices":[{"delta":{"reasoning":{"effort":"high"},"reasoning_details":[{"type":"reasoning.text"}],"content":"Three."}}]}
        \\
        \\data: {"choices":[{"delta":{"reasoning_content":"","content":""}},{"delta":{"content":"another reply"}}]}
        \\
        \\
    );

    try testing.expectEqual(@as(usize, 3), decoded.items.len);
    try testing.expectEqualDeep(Item{ .delta = .{ .part = 0, .hidden = true, .text = "One" } }, decoded.items[0]);
    try testing.expectEqualDeep(Item{ .delta = .{ .part = 0, .hidden = true, .text = " two." } }, decoded.items[1]);
    try testing.expectEqualDeep(Item{ .delta = .{ .part = 1, .hidden = false, .text = "Three." } }, decoded.items[2]);
}

test "an answer says its input once it counts any, and nothing after its end" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const silent = try format.decode(arena.allocator(), "",
        \\data: {"choices":[],"usage":{"prompt_tokens":0}}
        \\
        \\data: {"choices":[],"usage":{}}
        \\
        \\data: {"object":"a chunk of tomorrow"}
        \\
        \\
    );

    try testing.expectEqual(@as(usize, 0), silent.items.len);

    const ended = try format.decode(arena.allocator(), "", comptime stopping("\"stop\"") ++ stopping("\"length\""));

    try testing.expectEqual(@as(usize, 2), ended.items.len);
    try testing.expectEqual(.finished, std.meta.activeTag(ended.items[1]));

    const late = try format.decode(arena.allocator(), ended.pending, comptime stopping("\"length\""));

    try testing.expectEqual(@as(usize, 0), late.items.len);
}

test "a fault is told by its name where it has one that says more than its status" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const cases = [_]struct { u16, []const u8, Category }{
        .{ 400, "{\"error\":{\"message\":\"Too long.\",\"type\":\"invalid_request_error\",\"code\":\"context_length_exceeded\"}}", .context_overflow },
        .{ 400, "{\"error\":{\"code\":400,\"message\":\"Too long.\",\"type\":\"exceed_context_size_error\"}}", .context_overflow },
        .{ 429, "{\"error\":{\"message\":\"Pay.\",\"type\":\"insufficient_quota\",\"code\":\"insufficient_quota\"}}", .auth },
        .{ 429, "{\"error\":{\"message\":\"Slow down.\",\"type\":\"requests\",\"code\":\"rate_limit_exceeded\"}}", .rate_limited },
        .{ 401, "{\"error\":{\"message\":\"No.\",\"type\":\"invalid_request_error\",\"code\":\"invalid_api_key\"}}", .auth },
        .{ 503, "{\"error\":{\"code\":503,\"message\":\"Loading model\",\"type\":\"unavailable_error\"}}", .unavailable },
        .{ 502, "{\"error\":\"Bad gateway\"}", .unavailable },
        .{ 404, "<html>", .invalid_request },
        .{ 500, "", .unavailable },
    };

    for (cases) |case| {
        const status, const body, const expected = case;

        try testing.expectEqual(expected, format.refuse(arena.allocator(), status, body));
    }
}

test "a fault in the middle of an answer ends it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const cases = [_]struct { []const u8, Category }{
        .{ "{\"error\":{\"code\":429,\"message\":\"Slow down.\"},\"choices\":[{\"delta\":{\"content\":\"\"},\"finish_reason\":\"error\"}]}", .rate_limited },
        .{ "{\"error\":{\"code\":\"context_length_exceeded\",\"message\":\"Too long.\"}}", .context_overflow },
        .{ "{\"error\":{\"message\":\"Something broke.\"}}", .unavailable },
    };

    for (cases) |case| {
        const data, const expected = case;
        const text = try std.mem.concat(arena.allocator(), u8, &.{ "data: ", data, "\n\ndata: [DONE]\n\n" });
        const decoded = try format.decode(arena.allocator(), "", text);

        try testing.expectEqual(@as(usize, 1), decoded.items.len);
        try testing.expectEqual(expected, decoded.items[0].failed);
    }
}

test "a chunk that is not what the format reads is malformed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const malformed = [_][]const u8{
        "data: not JSON\n\n",
        "data: [done]\n\n",
        "data: {\"choices\":7}\n\n",
        "data: {\"choices\":[{\"delta\":{\"content\":7}}]}\n\n",
        "data: {\"choices\":[{\"finish_reason\":7}]}\n\n",
        "data: {\"usage\":{\"prompt_tokens\":-1}}\n\n",
    };

    for (malformed) |text| {
        try testing.expectError(error.Malformed, format.decode(arena.allocator(), "", text));
    }
}

test "decoding arbitrary bytes does not crash, and a cut does not change the items" {
    try testing.fuzz({}, fuzzDecode, .{ .corpus = &.{sse.seed(answer, answer.len / 3)} });
}

fn fuzzDecode(context: void, smith: *testing.Smith) !void {
    _ = context;

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var bytes: [2048]u8 = undefined;

    const len = smith.slice(&bytes);
    const cut = smith.valueRangeAtMost(u32, 0, len);

    _ = format.refuse(arena.allocator(), 400, bytes[0..len]);

    // What decodes whole decodes in two pieces, into the same items.
    const whole = format.decode(arena.allocator(), "", bytes[0..len]) catch return;
    const head = try format.decode(arena.allocator(), "", bytes[0..cut]);
    const tail = try format.decode(arena.allocator(), head.pending, bytes[cut..len]);
    const items = try std.mem.concat(arena.allocator(), Item, &.{ head.items, tail.items });

    try testing.expectEqualDeep(whole.items, items);
}
