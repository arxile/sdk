// SPDX-License-Identifier: MPL-2.0

//! The wire format of the OpenAI Chat Completions API, which the servers
//! of many providers and the local ones speak. A request is the body of
//! `POST /chat/completions` under the address of the endpoint, and its
//! answer is an event stream of chunks that ends with `[DONE]`.

const std = @import("std");
const effects = @import("effects");

const answer_zig = @import("../../answer.zig");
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
    .name = "chat_completions",
    .measure = transcript.measure,
    .encode = encode,
    .frame = sse.frame,
    .decode = sse.Reader(State).decode,
    .end = sse.Reader(State).end,
    .refuse = fault_zig.Reader(Fault).refuse,
};

/// The members that are null are left out.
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

    temperature: ?f64,
    top_p: ?f64,
    frequency_penalty: ?f64,
    presence_penalty: ?f64,
    /// The API takes 64 bits with a sign.
    seed: ?i64,
    stop: ?[]const []const u8,
    /// The API of OpenAI has none of these, and the servers of other
    /// models do. The last has one of two names.
    top_k: ?u32,
    min_p: ?f64,
    repetition_penalty: ?f64,
    repeat_penalty: ?f64,
};

/// A message as this API and the Responses API after it write one.
pub const Message = struct {
    role: Role,
    content: []const u8,

    pub const Role = enum { assistant, system, user };
};

/// Messages, each as one string of its texts.
pub fn joined(arena: Allocator, turns: []const transcript.Message) Allocator.Error![]const Message {
    const messages = try arena.alloc(Message, turns.len);

    for (turns, messages) |turn, *message| {
        message.* = .{
            .role = switch (turn.role) {
                .speaker => .assistant,
                .other => .user,
                .system => .system,
            },
            .content = try transcript.paragraphs(arena, turn.texts),
        };
    }

    return messages;
}

fn encode(arena: Allocator, target: effects.format.Target, request: effects.Request.Generate) Allocator.Error!Call {
    const written = try transcript.write(arena, target.quirks, request);
    const messages = try joined(arena, written.messages);
    const parameters = request.parameters;
    const quirks = target.quirks;

    const body = try std.json.Stringify.valueAlloc(arena, Body{
        .model = target.model,
        .max_completion_tokens = if (quirks.max_tokens) null else request.reply,
        .max_tokens = if (quirks.max_tokens) request.reply else null,
        .messages = if (written.system) |system|
            try std.mem.concat(arena, Message, &.{ &.{.{ .role = .system, .content = system }}, messages })
        else
            messages,

        .temperature = fraction(parameters.temperature),
        .top_p = fraction(parameters.top_p),
        .frequency_penalty = fraction(parameters.frequency_penalty),
        .presence_penalty = fraction(parameters.presence_penalty),
        .seed = if (parameters.seed) |seed| @bitCast(seed) else null,
        .stop = if (parameters.stop.len == 0) null else parameters.stop,
        .top_k = parameters.top_k,
        .min_p = fraction(parameters.min_p),
        .repetition_penalty = if (quirks.repeat_penalty) null else fraction(parameters.repetition_penalty),
        .repeat_penalty = if (quirks.repeat_penalty) fraction(parameters.repetition_penalty) else null,
    }, .{ .emit_null_optional_fields = false });

    return .{
        .path = "/chat/completions",
        .headers = &.{.json},
        .key = .bearer,
        .body = body,
        .resumes = written.resumes,
    };
}

/// What the format remembers of an answer from event to event.
const State = struct {
    parts: answer_zig.Parts = .{},
    /// Why the answer stops, which a chunk says before the stream ends.
    stop: Stop = .none,

    /// Not every server marks the end of its stream. An answer that named
    /// the reason of its stop ends by it, and one that named none was cut.
    pub fn cut(state: State) Item {
        return state.stop.item();
    }

    pub fn take(state: *State, arena: Allocator, items: *std.ArrayList(Item), event: sse.Event) DecodeError!?Item {
        if (std.mem.eql(u8, event.data, "[DONE]")) return state.stop.item();

        const chunk = try sse.json(Chunk, arena, event.data, sse.lenient);

        if (chunk.@"error") |fault| return fault_zig.broken(fault);

        if (answer_zig.count(chunk.usage, "prompt_tokens")) |input| try items.append(arena, .{ .input = input });

        // A request asks for one reply.
        if (chunk.choices.len == 0) return null;

        const choice = chunk.choices[0];

        for ([_]std.json.Value{ choice.delta.reasoning_content, choice.delta.reasoning }) |thought| {
            switch (thought) {
                .string => |text| try state.parts.add(arena, items, .thought, text),
                else => {},
            }
        }

        if (choice.delta.content) |text| try state.parts.add(arena, items, .reply, text);

        if (choice.finish_reason) |reason| state.stop = std.meta.stringToEnum(Stop, reason) orelse .unknown;

        return null;
    }
};

const Stop = enum {
    none,
    content_filter,
    @"error",
    function_call,
    length,
    stop,
    tool_calls,
    unknown,

    fn item(stop: Stop) Item {
        return switch (stop) {
            .stop => .finished,
            .length => .truncated,
            .content_filter => .{ .failed = .refused },
            .@"error" => .{ .failed = .unavailable },
            // A request holds no tool, and an answer names its reason.
            .none, .function_call, .tool_calls, .unknown => .{ .failed = .invalid_response },
        };
    }
};

const Chunk = struct {
    choices: []const Choice = &.{},
    /// What the request took, read as any value: a count that is not one
    /// is no report.
    usage: std.json.Value = .null,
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
};

/// A fault as this API and the Responses API after it tell one.
pub const Fault = struct {
    type: ?[]const u8 = null,
    /// A name at some servers and the status of an HTTP answer at others.
    code: std.json.Value = .null,
    /// What the provider says of the fault, which is shown as it is.
    message: std.json.Value = .null,

    /// The names of a fault that say more than a status does, or that
    /// come where no status does, in the middle of an answer.
    const Name = enum {
        context_length_exceeded,
        credit_balance_exhausted,
        exceed_context_size_error,
        insufficient_quota,
        invalid_prompt,
        model_not_found,
        project_spend_limit_exceeded,
        rate_limit_exceeded,
        server_error,
        server_is_overloaded,
        slow_down,

        /// Null for no name, and for one the format does not know.
        fn category(text: ?[]const u8) ?Category {
            return switch (std.meta.stringToEnum(Name, text orelse return null) orelse return null) {
                .context_length_exceeded, .exceed_context_size_error => .context_overflow,
                // A balance that ran out withholds the account, where a
                // rate that was passed only asks to wait.
                .credit_balance_exhausted, .insufficient_quota, .project_spend_limit_exceeded => .auth,
                .rate_limit_exceeded, .slow_down => .rate_limited,
                .server_error, .server_is_overloaded => .unavailable,
                .invalid_prompt, .model_not_found => .invalid_request,
            };
        }
    };

    /// Null for a fault that says nothing the format knows. A name comes
    /// before a status, since it says more.
    pub fn category(fault: Fault) ?Category {
        return Name.category(fault_zig.named(fault.code)) orelse
            Name.category(fault.type) orelse
            fault_zig.coded(fault.code);
    }
};

const testing = std.testing;

const ann = transcript.sample.ann;
const bo = transcript.sample.bo;
const asked = transcript.sample.asked;
const began = transcript.sample.began;
const said = transcript.sample.said;

test "a request becomes the body of a call that names how its key travels" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const turns = [_]effects.Request.Turn{
        said(ann, "Hello."),
        said(ann, "Are you \"there\"?"),
        said(bo, "Good morning."),
        said(ann, "You are early."),
    };

    const call = try format.encode(arena.allocator(), .{ .model = "a-model" }, asked(bo, &turns));

    try testing.expectEqualStrings("/chat/completions", call.path);
    try testing.expectEqualStrings("authorization", call.key.?.header);
    try testing.expectEqualStrings("Bearer ", call.key.?.prefix);
    try testing.expectEqual(1, call.headers.len);
    try testing.expectEqualStrings("content-type", call.headers[0].name);
    try testing.expectEqualStrings("application/json", call.headers[0].value);

    try testing.expectEqualStrings(
        "{\"model\":\"a-model\",\"max_completion_tokens\":512,\"stream\":true," ++
            "\"stream_options\":{\"include_usage\":true},\"messages\":[" ++
            "{\"role\":\"user\",\"content\":\"Hello.\\n\\nAre you \\\"there\\\"?\"}," ++
            "{\"role\":\"assistant\",\"content\":\"Good morning.\"}," ++
            "{\"role\":\"user\",\"content\":\"You are early.\"}]}",
        call.body,
    );

    // An endpoint that knows the limit only by its older name is given that.
    const older = try format.encode(arena.allocator(), .{ .model = "a-model", .quirks = .{ .max_tokens = true } }, asked(bo, &turns));

    try testing.expectStringStartsWith(older.body, "{\"model\":\"a-model\",\"max_tokens\":512,\"stream\":true,");
}

test "a system text is the first message, and what stands among the others is a turn of another or a message of its own" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const plain = try format.encode(arena.allocator(), .{ .model = "m" }, transcript.sample.full);

    try testing.expectEqualStrings(
        "{\"model\":\"m\",\"max_completion_tokens\":512,\"stream\":true,\"stream_options\":{\"include_usage\":true},\"messages\":[" ++
            "{\"role\":\"system\",\"content\":\"Bo is tall.\\n\\nAnn is early.\"}," ++
            "{\"role\":\"user\",\"content\":\"It begins.\\n\\nHello.\"}," ++
            "{\"role\":\"assistant\",\"content\":\"Yes?\"}," ++
            "{\"role\":\"user\",\"content\":\"It rains.\\n\\nBo?\\n\\nBe brief.\"}]," ++
            "\"temperature\":0.7,\"top_p\":0.95,\"frequency_penalty\":-0.5,\"presence_penalty\":0.25,\"seed\":-1,\"stop\":[\"\\n\\n\",\"\\nAnn:\"]," ++
            "\"top_k\":40,\"min_p\":0.05,\"repetition_penalty\":1.1}",
        plain.body,
    );

    const other = try format.encode(arena.allocator(), .{ .model = "m", .quirks = .{ .repeat_penalty = true, .system_inside = true } }, transcript.sample.full);

    try testing.expect(std.mem.find(u8, other.body, "{\"role\":\"assistant\",\"content\":\"Yes?\"}," ++
        "{\"role\":\"system\",\"content\":\"It rains.\"},{\"role\":\"user\",\"content\":\"Bo?\"},{\"role\":\"system\",\"content\":\"Be brief.\"}],") != null);
    try testing.expectStringEndsWith(other.body, "\"min_p\":0.05,\"repeat_penalty\":1.1}");
}

test "a request that ends with a reply of the speaker is closed, unless the endpoint continues a reply cut short" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const closed = try format.encode(arena.allocator(), .{ .model = "m" }, asked(bo, &.{said(bo, "Good mor")}));
    const open = try format.encode(arena.allocator(), .{ .model = "m", .quirks = .{ .prefill = true } }, asked(bo, &.{began(bo, "Good mor")}));

    try testing.expectStringEndsWith(closed.body, "{\"role\":\"user\",\"content\":\"" ++ transcript.closing ++ "\"}]}");
    try testing.expectStringEndsWith(open.body, "{\"role\":\"assistant\",\"content\":\"Good mor\"}]}");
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

const answer_items = [_]Item{
    .{ .delta = .{ .part = 0, .hidden = true, .text = "She is early." } },
    .{ .delta = .{ .part = 1, .hidden = false, .text = "Good " } },
    .{ .delta = .{ .part = 1, .hidden = false, .text = "\"morning\"." } },
    .{ .input = 125 },
    .finished,
};

test "an answer decodes into its items, cut anywhere" {
    try effects.format.check.expectItems(format, &answer_items, answer);
}

/// An answer of one chunk that stops for `reason`, written as JSON.
fn stopping(comptime reason: []const u8) []const u8 {
    return "data: {\"choices\":[{\"delta\":{\"content\":\"Good mor\"},\"finish_reason\":" ++ reason ++ "}]}\n\n" ++
        "data: [DONE]\n\n";
}

test "an answer ends as the reason of its stop says, and does so without the marker of its end" {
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
        const items: []const Item = &.{ .{ .delta = .{ .part = 0, .hidden = false, .text = "Good mor" } }, expected };
        const unmarked = std.mem.cutSuffix(u8, text, "data: [DONE]\n\n").?;

        try effects.format.check.expectItems(format, items, text);
        try testing.expectEqualDeep(items, try effects.format.check.readAll(arena.allocator(), format, &.{unmarked}));
    }

    // A stream that ends before its first chunk was cut.
    const none = try effects.format.check.readAll(arena.allocator(), format, &.{});

    try testing.expectEqualDeep(&[_]Item{.{ .failed = .invalid_response }}, none);
}

test "a thought is read under either of its names, and only as text" {
    try effects.format.check.expectItems(format, &.{
        .{ .delta = .{ .part = 0, .hidden = true, .text = "One" } },
        .{ .delta = .{ .part = 0, .hidden = true, .text = " two." } },
        .{ .delta = .{ .part = 1, .hidden = false, .text = "Three." } },
    },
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
}

test "an answer says its input once it counts any, and nothing after its end" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const silent = try format.decode(arena.allocator(), "",
        \\data: {"choices":[],"usage":{"prompt_tokens":0}}
        \\
        \\data: {"choices":[],"usage":{}}
        \\
        \\data: {"choices":[],"usage":{"prompt_tokens":-1}}
        \\
        \\data: {"choices":[],"usage":"none"}
        \\
        \\data: {"object":"a chunk of tomorrow"}
        \\
        \\
    );

    try testing.expectEqual(0, silent.items.len);

    const ended = try effects.format.check.read(arena.allocator(), format, &.{
        comptime stopping("\"stop\"") ++ stopping("\"length\""),
        stopping("\"length\""),
    });

    try testing.expectEqual(2, ended.len);
    try testing.expectEqual(.finished, ended[1]);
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

        try testing.expectEqual(expected, format.refuse(arena.allocator(), status, body).category);
    }
}

test "a fault carries the words of the provider, and nothing else of its body" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    // A server may write the account beside the fault, which is not passed on.
    const long = "This endpoint's maximum context length is 200000 tokens.";
    const body = "{\"error\":{\"message\":\"" ++ long ++ "\",\"code\":400,\"metadata\":{\"provider_name\":null}},\"user_id\":\"user_1\"}";

    try testing.expectEqualDeep(Item.Fault{ .category = .invalid_request, .message = long }, format.refuse(arena.allocator(), 400, body));

    const decoded = try format.decode(arena.allocator(), "",
        \\data: {"error":{"code":502,"message":"Provider disconnected unexpectedly"},"choices":[{"delta":{"content":""},"finish_reason":"error"}]}
        \\
        \\
    );

    try testing.expectEqualDeep(Item{ .failed = .{ .category = .unavailable, .message = "Provider disconnected unexpectedly" } }, decoded.items[0]);

    // A body that is no fault says nothing, and neither does a message
    // that is no text.
    try testing.expectEqualDeep(Item.Fault.unavailable, format.refuse(arena.allocator(), 503, "Service Unavailable"));
    try testing.expectEqualDeep(Item.Fault.auth, format.refuse(arena.allocator(), 401, "{\"error\":{\"message\":{\"text\":\"No.\"}}}"));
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

        try testing.expectEqual(1, decoded.items.len);
        try testing.expectEqual(expected, decoded.items[0].failed.category);
    }
}

test "a chunk that is not what the format reads is malformed" {
    try effects.format.check.expectMalformed(format, &.{
        "data: not JSON\n\n",
        "data: [done]\n\n",
        "data: {\"choices\":7}\n\n",
        "data: {\"choices\":[{\"delta\":{\"content\":7}}]}\n\n",
        "data: {\"choices\":[{\"finish_reason\":7}]}\n\n",
    });
}

test "decoding arbitrary bytes does not crash, and a cut does not change the items" {
    try testing.fuzz(format, effects.format.check.fuzz, .{ .corpus = &.{effects.format.check.seed(answer, answer.len / 3)} });
}
