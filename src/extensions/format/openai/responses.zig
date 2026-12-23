// SPDX-License-Identifier: MPL-2.0

//! The wire format of the OpenAI Responses API. A request is the body of
//! `POST /responses` under the address of the endpoint, and its answer is
//! an event stream whose events say their kind in the `type` of their data.
//! A request asks the provider to store nothing, and carries its history
//! itself.

const std = @import("std");
const effects = @import("effects");

const answer_zig = @import("../../answer.zig");
const chat = @import("chat_completions.zig");
const fault_zig = @import("../../fault.zig");
const sse = @import("../../sse.zig");
const transcript = @import("../../transcript.zig");

const Allocator = std.mem.Allocator;
const Call = effects.format.Call;
const Category = effects.Category;
const DecodeError = effects.format.DecodeError;
const Item = effects.Item;
const fraction = transcript.fraction;

pub const format: effects.format.Format = .{
    .name = "responses",
    .measure = transcript.measure,
    .encode = encode,
    .frame = sse.frame,
    .decode = sse.Reader(State).decode,
    .end = sse.Reader(State).end,
    .refuse = fault_zig.Reader(chat.Fault).refuse,
};

/// The members that are null are left out. Of the parameters by which a
/// model chooses its words the API has two.
const Body = struct {
    model: []const u8,
    /// The limit covers what the model thinks as well as what it replies.
    max_output_tokens: u32,
    stream: bool = true,
    /// The provider keeps nothing of the conversation, which the request
    /// carries whole.
    store: bool = false,
    /// The system text.
    instructions: ?[]const u8,
    input: []const Entry,
    temperature: ?f64,
    top_p: ?f64,
};

/// A message of the history as an item of the input. The API reads a
/// message that names no type; a server that speaks it may read a reply
/// only by its type.
const Entry = struct {
    type: enum { message } = .message,
    role: chat.Message.Role,
    content: []const u8,
};

fn encode(arena: Allocator, target: effects.format.Target, request: effects.Request.Generate) Allocator.Error!Call {
    const written = try transcript.write(arena, target.quirks, request);
    const messages = try chat.joined(arena, written.messages);
    const input = try arena.alloc(Entry, messages.len);

    for (messages, input) |message, *entry| entry.* = .{ .role = message.role, .content = message.content };

    const body = try std.json.Stringify.valueAlloc(arena, Body{
        .model = target.model,
        .max_output_tokens = request.reply,
        .instructions = written.system,
        .input = input,
        .temperature = fraction(request.parameters.temperature),
        .top_p = fraction(request.parameters.top_p),
    }, .{ .emit_null_optional_fields = false });

    return .{
        .path = "/responses",
        .headers = &.{.json},
        .key = .bearer,
        .body = body,
        .resumes = written.resumes,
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
            .@"response.output_text.delta" => try state.add(arena, items, .reply, data),
            .@"response.reasoning_summary_text.delta", .@"response.reasoning_text.delta" => |kind| {
                // A server may tell every thought in both kinds of event,
                // so an answer is read in the kind it uses first.
                if (state.thought == null) state.thought = kind;

                if (state.thought == kind) try state.add(arena, items, .thought, data);
            },
            .@"response.refusal.delta" => {
                state.refused = true;

                try state.add(arena, items, .reply, data);
            },
            .@"response.completed", .@"response.incomplete" => |kind| {
                const told = try sse.json(struct { response: Response = .{} }, arena, data, sse.lenient);

                if (answer_zig.count(told.response.usage, "input_tokens")) |input| try items.append(arena, .{ .input = input });

                if (state.refused) return .{ .failed = .refused };

                return if (kind == .@"response.completed") .finished else told.response.incomplete();
            },
            .@"response.failed" => {
                const told = try sse.json(struct { response: Response = .{} }, arena, data, sse.lenient);

                return fault_zig.broken(told.response.@"error" orelse chat.Fault{});
            },
            .@"error" => {
                // The event holds the fault itself, or holds it as the body
                // of an answer that is no success does.
                const told = try sse.json(struct {
                    code: std.json.Value = .null,
                    message: std.json.Value = .null,
                    @"error": ?chat.Fault = null,
                }, arena, data, sse.lenient);

                const fault: chat.Fault = told.@"error" orelse .{ .code = told.code, .message = told.message };

                return fault_zig.broken(fault);
            },
        }

        return null;
    }

    /// Adds the text that a delta carries to the part of its kind.
    fn add(state: *State, arena: Allocator, items: *std.ArrayList(Item), kind: answer_zig.Parts.Kind, data: []const u8) DecodeError!void {
        const told = try sse.json(struct { delta: []const u8 }, arena, data, sse.lenient);

        try state.parts.add(arena, items, kind, told.delta);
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
    @"response.failed",
    @"response.incomplete",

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

const testing = std.testing;

const ann = transcript.sample.ann;
const bo = transcript.sample.bo;
const asked = transcript.sample.asked;
const said = transcript.sample.said;

test "a request becomes the body of a call that stores nothing at the provider" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const call = try format.encode(arena.allocator(), .{ .model = "a-model" }, asked(bo, &.{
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

test "a system text is the instructions, and what stands among the messages is a turn of another or a message of its own" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const plain = try format.encode(arena.allocator(), .{ .model = "m" }, transcript.sample.full);

    // The API has no place for the other parameters.
    try testing.expectEqualStrings(
        "{\"model\":\"m\",\"max_output_tokens\":512,\"stream\":true,\"store\":false,\"instructions\":\"Bo is tall.\\n\\nAnn is early.\",\"input\":[" ++
            "{\"type\":\"message\",\"role\":\"user\",\"content\":\"It begins.\\n\\nHello.\"}," ++
            "{\"type\":\"message\",\"role\":\"assistant\",\"content\":\"Yes?\"}," ++
            "{\"type\":\"message\",\"role\":\"user\",\"content\":\"It rains.\\n\\nBo?\\n\\nBe brief.\"}]," ++
            "\"temperature\":0.7,\"top_p\":0.95}",
        plain.body,
    );

    const inside = try format.encode(arena.allocator(), .{ .model = "m", .quirks = .{ .system_inside = true } }, transcript.sample.full);

    try testing.expect(std.mem.find(u8, inside.body, "{\"type\":\"message\",\"role\":\"system\",\"content\":\"Be brief.\"}],") != null);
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

const answer_items = [_]Item{
    .{ .delta = .{ .part = 0, .hidden = true, .text = "She is " } },
    .{ .delta = .{ .part = 0, .hidden = true, .text = "early." } },
    .{ .delta = .{ .part = 1, .hidden = false, .text = "Good " } },
    .{ .delta = .{ .part = 1, .hidden = false, .text = "\"morning\"." } },
    .{ .input = 125 },
    .finished,
};

test "an answer decodes into its items, cut anywhere" {
    try effects.format.check.expectItems(format, &answer_items, answer);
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

    try testing.expectEqual(3, told.len);
    try testing.expectEqualDeep(Item{ .delta = .{ .part = 0, .hidden = true, .text = "She is " } }, told[0]);
    try testing.expectEqualDeep(Item{ .delta = .{ .part = 0, .hidden = true, .text = "early." } }, told[1]);
}

/// An answer of one delta that ends with `event`, written as JSON.
fn ending(comptime event: []const u8) []const u8 {
    return "data: {\"type\":\"response.output_text.delta\",\"delta\":\"Good mor\"}\n\n" ++
        "data: " ++ event ++ "\n\n";
}

test "an answer ends as its last event says" {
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

        try effects.format.check.expectItems(format, &.{ .{ .delta = .{ .part = 0, .hidden = false, .text = "Good mor" } }, expected }, text);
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

    try testing.expectEqual(4, decoded.items.len);
    try testing.expectEqualDeep(Item{ .delta = .{ .part = 0, .hidden = false, .text = "I will " } }, decoded.items[0]);
    try testing.expectEqualDeep(Item{ .delta = .{ .part = 0, .hidden = false, .text = "not." } }, decoded.items[1]);
    try testing.expectEqual(9, decoded.items[2].input);
    try testing.expectEqual(.refused, decoded.items[3].failed.category);

    // A refusal that was cut at the limit is a refusal still.
    const cut = try format.decode(arena.allocator(), "",
        \\data: {"type":"response.refusal.delta","delta":"I will "}
        \\
        \\data: {"type":"response.incomplete","response":{"incomplete_details":{"reason":"max_output_tokens"}}}
        \\
        \\
    );

    try testing.expectEqual(.refused, cut.items[1].failed.category);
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

    try testing.expectEqual(0, silent.items.len);

    const done = "{\"type\":\"response.completed\",\"response\":{\"usage\":{\"input_tokens\":0}}}";
    const ended = try effects.format.check.read(arena.allocator(), format, &.{
        comptime ending(done) ++ ending(done),
        ending(done),
    });

    try testing.expectEqual(2, ended.len);
    try testing.expectEqual(.finished, ended[1]);

    // An answer whose stream stops before the event that ends it was cut.
    const stopped = try effects.format.check.readAll(arena.allocator(), format, &.{
        "data: {\"type\":\"response.output_text.delta\",\"delta\":\"Good mor\"}\n\n",
    });

    try testing.expectEqual(2, stopped.len);
    try testing.expectEqual(.invalid_response, stopped[1].failed.category);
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

    try effects.format.check.expectMalformed(format, &.{
        "event: response.completed\ndata: not JSON\n\n",
        "data: {\"type\":\"response.output_text.delta\"}\n\n",
        "data: {\"type\":\"response.output_text.delta\",\"delta\":7}\n\n",
        "data: {\"type\":\"response.completed\",\"response\":7}\n\n",
        "data: {\"type\":\"response.failed\",\"response\":{\"error\":7}}\n\n",
    });

    // A count that is no count is no report, and the answer ends all the
    // same.
    for ([_][]const u8{ "{\"input_tokens\":-1}", "{\"input_tokens\":\"many\"}", "7" }) |usage| {
        const ended = try effects.format.check.read(arena.allocator(), format, &.{
            try std.mem.concat(arena.allocator(), u8, &.{ "data: {\"type\":\"response.completed\",\"response\":{\"usage\":", usage, "}}\n\n" }),
        });

        try testing.expectEqual(1, ended.len);
        try testing.expectEqual(.finished, ended[0]);
    }
}

test "decoding arbitrary bytes does not crash, and a cut does not change the items" {
    try testing.fuzz(format, effects.format.check.fuzz, .{ .corpus = &.{effects.format.check.seed(answer, answer.len / 3)} });
}
