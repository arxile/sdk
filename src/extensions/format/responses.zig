// SPDX-License-Identifier: MPL-2.0

//! The wire format of the OpenAI Responses API. A request is the body of
//! `POST /responses` under the address of the endpoint, and its answer is
//! an event stream whose events say their kind in the `type` of their data.
//! A request asks the provider to store nothing, and carries its history
//! itself.

const std = @import("std");
const effects = @import("effects");

const answer_zig = @import("../answer.zig");
const chat = @import("chat_completions.zig");
const sse = @import("../sse.zig");
const status_zig = @import("../status.zig");
const transcript = @import("../transcript.zig");

const Allocator = std.mem.Allocator;
const Call = effects.format.Call;
const Category = effects.Category;
const DecodeError = effects.format.DecodeError;
const Item = effects.Item;

pub const format: effects.format.Format = .{
    .measure = transcript.measure,
    .encode = encode,
    .frame = sse.frame,
    .decode = sse.Reader(State).decode,
    .end = sse.Reader(State).end,
    .refuse = refuse,
};

const headers = [_]effects.format.Header{
    .{ .name = "content-type", .value = "application/json" },
};

const Body = struct {
    model: []const u8,
    /// The limit covers what the model thinks as well as what it replies.
    max_output_tokens: u32,
    stream: bool = true,
    /// The provider keeps nothing of the conversation, which the request
    /// carries whole.
    store: bool = false,
    input: []const Entry,
};

/// A message of the history as an item of the input. The API reads a
/// message that names no type; a server that speaks it may read a reply
/// only by its type.
const Entry = struct {
    type: enum { message } = .message,
    role: @FieldType(chat.Message, "role"),
    content: []const u8,
};

fn encode(arena: Allocator, target: effects.format.Target, request: effects.Request.Generate) Allocator.Error!Call {
    const messages = try chat.written(arena, target, request);
    const input = try arena.alloc(Entry, messages.len);

    for (messages, input) |message, *entry| entry.* = .{ .role = message.role, .content = message.content };

    const body = try std.json.Stringify.valueAlloc(arena, Body{
        .model = target.model,
        .max_output_tokens = request.reply,
        .input = input,
    }, .{});

    return .{
        .path = "/responses",
        .headers = &headers,
        .key = .{ .header = "authorization", .prefix = "Bearer " },
        .body = body,
    };
}

/// What the format remembers of an answer from event to event.
const State = struct {
    parts: answer_zig.Parts = .{},
    /// The model declined to reply, which it says in a text of its own
    /// before the answer ends as any other.
    refused: bool = false,
    /// The kind of event that the answer tells its thoughts in.
    thought: ?Kind = null,

    /// An answer says when it ends; one that only stops was cut.
    pub fn cut(state: State) Item {
        _ = state;

        return .{ .failed = .invalid_response };
    }

    /// An event of a kind that the format does not read may carry
    /// anything, the marker that some servers end a stream with among it.
    pub fn take(state: *State, arena: Allocator, items: *std.ArrayList(Item), event: sse.Event) DecodeError!?Item {
        const data = event.data;

        switch (try sse.kind(Kind, arena, event) orelse return null) {
            .@"response.output_text.delta" => try state.add(arena, items, false, data),
            .@"response.reasoning_summary_text.delta", .@"response.reasoning_text.delta" => |kind| {
                // A server may tell every thought in both kinds of event,
                // so an answer is read in the kind it uses first.
                if (state.thought == null) state.thought = kind;

                if (state.thought == kind) try state.add(arena, items, true, data);
            },
            .@"response.refusal.delta" => {
                state.refused = true;

                try state.add(arena, items, false, data);
            },
            .@"response.completed" => {
                const told = try sse.json(struct { response: Response = .{} }, arena, data, sse.lenient);

                try count(arena, items, told.response);

                return if (state.refused) .{ .failed = .refused } else .finished;
            },
            .@"response.incomplete" => {
                const told = try sse.json(struct { response: Response = .{} }, arena, data, sse.lenient);

                try count(arena, items, told.response);

                return if (state.refused) .{ .failed = .refused } else told.response.incomplete();
            },
            .@"response.failed" => {
                const told = try sse.json(struct { response: Response = .{} }, arena, data, sse.lenient);
                const fault = told.response.@"error" orelse chat.Fault{};

                return .{ .failed = fault.told(.unavailable) };
            },
            .@"error" => {
                // The event holds the fault itself, or holds it as the body
                // of an answer that is no success does.
                const told = try sse.json(struct {
                    code: std.json.Value = .null,
                    message: std.json.Value = .null,
                    @"error": ?chat.Fault = null,
                }, arena, data, sse.lenient);

                const fault = told.@"error" orelse chat.Fault{ .code = told.code, .message = told.message };

                // A fault in the middle of an answer is one of the provider,
                // unless it says otherwise.
                return .{ .failed = fault.told(.unavailable) };
            },
        }

        return null;
    }

    /// Adds the text that a delta carries to the part of its kind.
    fn add(state: *State, arena: Allocator, items: *std.ArrayList(Item), hidden: bool, data: []const u8) DecodeError!void {
        const told = try sse.json(struct { delta: []const u8 }, arena, data, sse.lenient);

        if (try state.parts.add(hidden, told.delta)) |delta| try items.append(arena, delta);
    }
};

/// The events of an answer that the format reads. Every other kind, and
/// there are many, tells it nothing that these do not.
const Kind = enum {
    @"response.output_text.delta",
    @"response.reasoning_summary_text.delta",
    @"response.reasoning_text.delta",
    @"response.refusal.delta",
    @"response.completed",
    @"response.incomplete",
    @"response.failed",
    @"error",
};

/// The response as the event that ends an answer carries it.
const Response = struct {
    /// Read as any value: a count that is not one is no report.
    usage: std.json.Value = .null,
    incomplete_details: ?struct { reason: ?[]const u8 = null } = null,
    @"error": ?chat.Fault = null,

    /// How a response that is incomplete ends its answer. The provider
    /// stopped the reply before its own end, at a limit of tokens, of
    /// messages, or of time, and the reply is cut whichever it was; only
    /// a filter says that the provider would not go on.
    fn incomplete(response: Response) Item {
        const details = response.incomplete_details orelse return .truncated;
        const filtered = std.mem.eql(u8, details.reason orelse "", "content_filter");

        return if (filtered) .{ .failed = .refused } else .truncated;
    }
};

/// Reports what the request took, which the end of an answer tells.
fn count(arena: Allocator, items: *std.ArrayList(Item), response: Response) Allocator.Error!void {
    const input = answer_zig.count(response.usage, "input_tokens") orelse return;

    // A server that does not count says zero, which is no report.
    if (input != 0) try items.append(arena, .{ .input = input });
}

fn refuse(arena: Allocator, status: u16, body: []const u8) Item.Fault {
    const otherwise = status_zig.category(status);

    const refused = sse.json(struct { @"error": chat.Fault = .{} }, arena, body, sse.lenient) catch
        return .{ .category = otherwise };

    return refused.@"error".told(otherwise);
}

const testing = std.testing;

const ann: effects.ParticipantId = .{ .bytes = @splat(0xa1) };
const bo: effects.ParticipantId = .{ .bytes = @splat(0xb0) };

fn said(author: effects.ParticipantId, comptime text: []const u8) effects.Request.Turn {
    return .{ .author = author, .name = "", .parts = &.{.{ .visibility = .all, .content = .{ .text = text } }} };
}

fn asked(turns: []const effects.Request.Turn) effects.Request.Generate {
    return .{ .generation = .{ .bytes = @splat(0x9e) }, .speaker = bo, .reply = 512, .transcript = turns };
}

test "a request becomes the body of a call that stores nothing at the provider" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const call = try format.encode(arena.allocator(), .{ .model = "a-model" }, asked(&.{
        said(ann, "Hello."),
        said(bo, "Good \"morning\"."),
        said(ann, "You are early."),
    }));

    try testing.expectEqualStrings("/responses", call.path);
    try testing.expectEqualStrings("authorization", call.key.?.header);
    try testing.expectEqualStrings("Bearer ", call.key.?.prefix);

    try testing.expectEqualStrings(
        "{\"model\":\"a-model\",\"max_output_tokens\":512,\"stream\":true,\"store\":false,\"input\":[" ++
            "{\"type\":\"message\",\"role\":\"user\",\"content\":\"Hello.\"}," ++
            "{\"type\":\"message\",\"role\":\"assistant\",\"content\":\"Good \\\"morning\\\".\"}," ++
            "{\"type\":\"message\",\"role\":\"user\",\"content\":\"You are early.\"}]}",
        call.body,
    );
}

/// An answer as a server writes one that tells a thought in two kinds of
/// event at once: the thought and the reply in two deltas each, and the
/// response with what the request took.
const answer =
    \\event: response.created
    \\data: {"type":"response.created","sequence_number":0,"response":{"id":"resp_1","status":"in_progress","usage":null}}
    \\
    \\event: response.output_item.added
    \\data: {"type":"response.output_item.added","sequence_number":1,"output_index":0,"item":{"type":"reasoning","id":"rs_1"}}
    \\
    \\event: response.reasoning_summary_text.delta
    \\data: {"type":"response.reasoning_summary_text.delta","sequence_number":2,"item_id":"rs_1","output_index":0,"summary_index":0,"delta":"She is "}
    \\
    \\event: response.reasoning_text.delta
    \\data: {"type":"response.reasoning_text.delta","sequence_number":3,"item_id":"rs_1","output_index":0,"content_index":0,"delta":"She is "}
    \\
    \\event: response.reasoning_summary_text.delta
    \\data: {"type":"response.reasoning_summary_text.delta","sequence_number":3,"item_id":"rs_1","output_index":0,"summary_index":0,"delta":"early."}
    \\
    \\event: response.reasoning_text.delta
    \\data: {"type":"response.reasoning_text.delta","sequence_number":3,"item_id":"rs_1","output_index":0,"content_index":0,"delta":"early."}
    \\
    \\event: response.output_text.delta
    \\data: {"type":"response.output_text.delta","sequence_number":4,"item_id":"msg_1","output_index":1,"content_index":0,"delta":"Good ","logprobs":[]}
    \\
    \\event: response.output_text.delta
    \\data: {"type":"response.output_text.delta","sequence_number":5,"item_id":"msg_1","output_index":1,"content_index":0,"delta":"\"morning\".","logprobs":[]}
    \\
    \\event: response.output_text.done
    \\data: {"type":"response.output_text.done","sequence_number":6,"item_id":"msg_1","output_index":1,"content_index":0,"text":"Good \"morning\"."}
    \\
    \\event: response.completed
    \\data: {"type":"response.completed","sequence_number":7,"response":{"id":"resp_1","status":"completed","usage":{"input_tokens":125,"input_tokens_details":{"cached_tokens":100},"output_tokens":7,"total_tokens":132}}}
    \\
    \\data: [DONE]
    \\
    \\
;

fn expectAnswer(items: []const Item) !void {
    try testing.expectEqual(@as(usize, 6), items.len);
    try testing.expectEqualDeep(Item{ .delta = .{ .part = 0, .hidden = true, .text = "She is " } }, items[0]);
    try testing.expectEqualDeep(Item{ .delta = .{ .part = 0, .hidden = true, .text = "early." } }, items[1]);
    try testing.expectEqualDeep(Item{ .delta = .{ .part = 1, .hidden = false, .text = "Good " } }, items[2]);
    try testing.expectEqualDeep(Item{ .delta = .{ .part = 1, .hidden = false, .text = "\"morning\"." } }, items[3]);
    try testing.expectEqual(@as(u64, 125), items[4].input);
    try testing.expectEqual(.finished, std.meta.activeTag(items[5]));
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

        try expectAnswer(try effects.format.check.read(arena.allocator(), format, &.{ answer[0..cut], answer[cut..] }));
    }
}

test "a thought is read in the kind of event that tells it first" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const told = try effects.format.check.read(arena.allocator(), format, &.{
        \\data: {"type":"response.reasoning_text.delta","delta":"She is "}
        \\
        \\data: {"type":"response.reasoning_summary_text.delta","delta":"A summary."}
        \\
        \\data: {"type":"response.reasoning_text.delta","delta":"early."}
        \\
        \\data: {"type":"response.completed","response":{}}
        \\
        \\
    });

    try testing.expectEqual(@as(usize, 3), told.len);
    try testing.expectEqualDeep(Item{ .delta = .{ .part = 0, .hidden = true, .text = "She is " } }, told[0]);
    try testing.expectEqualDeep(Item{ .delta = .{ .part = 0, .hidden = true, .text = "early." } }, told[1]);
}

/// An answer of one delta that ends with `event`, written as JSON.
fn ending(comptime event: []const u8) []const u8 {
    return "data: {\"type\":\"response.output_text.delta\",\"delta\":\"Good mor\"}\n\n" ++
        "data: " ++ event ++ "\n\n";
}

test "an answer ends as its last event says" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const cases = [_]struct { []const u8, Item }{
        .{ ending("{\"type\":\"response.completed\",\"response\":{}}"), .finished },
        .{ ending("{\"type\":\"response.completed\"}"), .finished },
        .{ ending("{\"type\":\"response.incomplete\",\"response\":{\"incomplete_details\":{\"reason\":\"max_output_tokens\"}}}"), .truncated },
        .{ ending("{\"type\":\"response.incomplete\",\"response\":{\"incomplete_details\":{\"reason\":\"content_filter\"}}}"), .{ .failed = .refused } },
        .{ ending("{\"type\":\"response.incomplete\",\"response\":{\"incomplete_details\":{\"reason\":\"reasoning_deadline_exceeded\"}}}"), .truncated },
        .{ ending("{\"type\":\"response.incomplete\",\"response\":{\"incomplete_details\":{\"reason\":\"a reason of tomorrow\"}}}"), .truncated },
        .{ ending("{\"type\":\"response.incomplete\",\"response\":{}}"), .truncated },
        .{ ending("{\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"rate_limit_exceeded\",\"message\":\"Slow down.\"}}}"), .{ .failed = .{ .category = .rate_limited, .message = "Slow down." } } },
        .{ ending("{\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"server_error\",\"message\":\"Sorry.\"}}}"), .{ .failed = .{ .category = .unavailable, .message = "Sorry." } } },
        .{ ending("{\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"invalid_prompt\",\"message\":\"No.\"}}}"), .{ .failed = .{ .category = .invalid_request, .message = "No." } } },
        .{ ending("{\"type\":\"response.failed\",\"response\":{}}"), .{ .failed = .unavailable } },
        .{ ending("{\"type\":\"error\",\"code\":\"context_length_exceeded\",\"message\":\"Too long.\",\"param\":null}"), .{ .failed = .{ .category = .context_overflow, .message = "Too long." } } },
        .{ ending("{\"type\":\"error\",\"code\":null,\"message\":\"Something broke.\"}"), .{ .failed = .{ .category = .unavailable, .message = "Something broke." } } },
        .{ ending("{\"type\":\"error\",\"error\":{\"code\":\"slow_down\",\"message\":\"Slow down.\"}}"), .{ .failed = .{ .category = .rate_limited, .message = "Slow down." } } },
        // Words that are no text say nothing.
        .{ ending("{\"type\":\"error\",\"code\":\"slow_down\",\"message\":{\"text\":\"Slow down.\"}}"), .{ .failed = .rate_limited } },
    };

    for (cases) |case| {
        const text, const expected = case;
        const decoded = try format.decode(arena.allocator(), "", text);

        try testing.expectEqual(@as(usize, 2), decoded.items.len);
        try testing.expectEqualStrings("Good mor", decoded.items[0].delta.text);
        try testing.expectEqualDeep(expected, decoded.items[1]);
    }
}

test "a reply that the model declined keeps its words and fails as refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const decoded = try format.decode(arena.allocator(), "",
        \\data: {"type":"response.refusal.delta","delta":"I will "}
        \\
        \\data: {"type":"response.refusal.delta","delta":"not."}
        \\
        \\data: {"type":"response.completed","response":{"usage":{"input_tokens":9}}}
        \\
        \\
    );

    try testing.expectEqual(@as(usize, 4), decoded.items.len);
    try testing.expectEqualDeep(Item{ .delta = .{ .part = 0, .hidden = false, .text = "I will " } }, decoded.items[0]);
    try testing.expectEqualDeep(Item{ .delta = .{ .part = 0, .hidden = false, .text = "not." } }, decoded.items[1]);
    try testing.expectEqual(@as(u64, 9), decoded.items[2].input);
    try testing.expectEqual(Category.refused, decoded.items[3].failed.category);

    // A refusal that was cut at the limit is a refusal still.
    const cut = try format.decode(arena.allocator(), "",
        \\data: {"type":"response.refusal.delta","delta":"I will "}
        \\
        \\data: {"type":"response.incomplete","response":{"incomplete_details":{"reason":"max_output_tokens"}}}
        \\
        \\
    );

    try testing.expectEqual(Category.refused, cut.items[1].failed.category);
}

test "an event that the format does not read tells nothing, and nothing follows the end" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const silent = try format.decode(arena.allocator(), "",
        \\data: {"type":"response.in_progress","response":7}
        \\
        \\data: {"type":"response.output_text.delta","delta":""}
        \\
        \\data: {"type":"an event of tomorrow"}
        \\
        \\data: [DONE]
        \\
        \\event: tomorrow
        \\data: not JSON
        \\
        \\
    );

    try testing.expectEqual(@as(usize, 0), silent.items.len);

    const done = "{\"type\":\"response.completed\",\"response\":{\"usage\":{\"input_tokens\":0}}}";
    const ended = try effects.format.check.read(arena.allocator(), format, &.{
        comptime ending(done) ++ ending(done),
        comptime ending(done),
    });

    try testing.expectEqual(@as(usize, 2), ended.len);
    try testing.expectEqual(.finished, std.meta.activeTag(ended[1]));

    // An answer whose stream stops before the event that ends it was cut.
    const stopped = try effects.format.check.readAll(arena.allocator(), format, &.{
        "data: {\"type\":\"response.output_text.delta\",\"delta\":\"Good mor\"}\n\n",
    });

    try testing.expectEqual(@as(usize, 2), stopped.len);
    try testing.expectEqual(Category.invalid_response, stopped[1].failed.category);
}

test "a fault in place of an answer is told by its name, or else by the status" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const cases = [_]struct { u16, []const u8, Category }{
        .{ 429, "{\"error\":{\"message\":\"Slow down.\",\"type\":\"rate_limit_error\",\"param\":null,\"code\":\"slow_down\"}}", .rate_limited },
        .{ 429, "{\"error\":{\"message\":\"Pay.\",\"type\":\"rate_limit_error\",\"code\":\"credit_balance_exhausted\"}}", .auth },
        .{ 503, "{\"error\":{\"message\":\"Busy.\",\"type\":\"service_unavailable_error\",\"code\":\"server_is_overloaded\"}}", .unavailable },
        .{ 404, "{\"error\":{\"message\":\"Which?\",\"type\":\"invalid_request_error\",\"code\":\"model_not_found\"}}", .invalid_request },
        .{ 401, "{\"error\":{\"message\":\"No.\",\"type\":\"invalid_request_error\",\"code\":null}}", .auth },
        .{ 500, "<html>", .unavailable },
    };

    for (cases) |case| {
        const status, const body, const expected = case;

        try testing.expectEqual(expected, format.refuse(arena.allocator(), status, body).category);
    }
}

test "an event that is not what its type says is malformed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const malformed = [_][]const u8{
        "event: response.completed\ndata: not JSON\n\n",
        "data: {\"type\":\"response.output_text.delta\"}\n\n",
        "data: {\"type\":\"response.output_text.delta\",\"delta\":7}\n\n",
        "data: {\"type\":\"response.completed\",\"response\":7}\n\n",
        "data: {\"type\":\"response.failed\",\"response\":{\"error\":7}}\n\n",
    };

    for (malformed) |text| {
        try testing.expectError(error.Malformed, format.decode(arena.allocator(), "", text));
    }

    // A count that is no count is no report, and the answer ends all the
    // same.
    for ([_][]const u8{ "{\"input_tokens\":-1}", "{\"input_tokens\":\"many\"}", "7" }) |usage| {
        const ended = try effects.format.check.read(arena.allocator(), format, &.{
            try std.mem.concat(arena.allocator(), u8, &.{ "data: {\"type\":\"response.completed\",\"response\":{\"usage\":", usage, "}}\n\n" }),
        });

        try testing.expectEqual(@as(usize, 1), ended.len);
        try testing.expectEqual(.finished, std.meta.activeTag(ended[0]));
    }
}

test "decoding arbitrary bytes does not crash, and a cut does not change the items" {
    try testing.fuzz(format, effects.format.check.fuzz, .{ .corpus = &.{effects.format.check.seed(answer, answer.len / 3)} });
}
