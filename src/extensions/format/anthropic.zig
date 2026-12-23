// SPDX-License-Identifier: MPL-2.0

//! The wire format of the Anthropic Messages API. A request is the body of
//! `POST /v1/messages`, and its answer is an event stream whose events say
//! their kind in the `type` of their data.

const std = @import("std");
const effects = @import("effects");

const answer_zig = @import("../answer.zig");
const fault_zig = @import("../fault.zig");
const sse = @import("../sse.zig");
const transcript = @import("../transcript.zig");

const Allocator = std.mem.Allocator;
const Call = effects.format.Call;
const Category = effects.Category;
const DecodeError = effects.format.DecodeError;
const Fraction = transcript.Fraction;
const Item = effects.Item;

/// The tokenizer of the newest models was seen to take 2.8 bytes to a
/// token of plain English, the least of any provider.
const rate: transcript.Rate = .{ .bytes = 5, .tokens = 2 };

pub const format: effects.format.Format = .{
    .name = "anthropic",
    .measure = transcript.Measured(rate).measure,
    .encode = encode,
    .frame = sse.frame,
    .decode = sse.Reader(State).decode,
    .end = sse.Reader(State).end,
    .refuse = fault_zig.Reader(Fault).refuse,
};

/// The members that are null are left out.
const Body = struct {
    model: []const u8,
    max_tokens: u32,
    stream: bool = true,
    system: ?[]const u8,
    messages: []const Message,
    stop_sequences: ?[]const []const u8,
    /// This version of the API refuses the three on every model.
    temperature: ?Fraction,
    top_p: ?Fraction,
    top_k: ?u32,

    const Message = struct {
        role: Role,
        content: []const Block,
    };

    const Role = enum { assistant, system, user };

    const Block = struct {
        type: enum { text } = .text,
        text: []const u8,
    };
};

fn encode(arena: Allocator, target: effects.format.Target, request: effects.Request.Generate) Allocator.Error!Call {
    const written = try transcript.write(arena, target.quirks, request);
    const turns = try settled(arena, written.messages);
    const messages = try arena.alloc(Body.Message, turns.len);
    const parameters = request.parameters;
    const sampling = target.quirks.sampling;

    for (turns, messages) |turn, *message| {
        const content = try arena.alloc(Body.Block, turn.texts.len);

        for (turn.texts, content) |text, *block| block.* = .{ .text = text };

        message.* = .{
            .role = switch (turn.role) {
                .speaker => .assistant,
                .other => .user,
                .system => .system,
            },
            .content = content,
        };
    }

    // The API takes no sequence of whitespace alone.
    var stops: std.ArrayList([]const u8) = .empty;

    for (parameters.stop) |stop| {
        if (!effects.blank(stop)) try stops.append(arena, stop);
    }

    const body = try std.json.Stringify.valueAlloc(arena, Body{
        .model = target.model,
        .max_tokens = request.reply,
        .system = written.system,
        .messages = messages,
        .stop_sequences = if (stops.items.len == 0) null else stops.items,
        .temperature = if (sampling) Fraction.of(parameters.temperature) else null,
        .top_p = if (sampling) Fraction.of(parameters.top_p) else null,
        .top_k = if (sampling) parameters.top_k else null,
    }, .{ .emit_null_optional_fields = false });

    return .{
        .path = "/v1/messages",
        .headers = &.{ .{ .name = "anthropic-version", .value = "2026-10-21" }, .json },
        .key = .{ .header = "x-api-key" },
        .body = body,
        .resumes = written.resumes,
    };
}

/// The messages as the API takes them: a system text only after a turn of
/// another, and before a reply or at the end. One that stands elsewhere is
/// a turn of another.
fn settled(arena: Allocator, messages: []const transcript.Message) Allocator.Error![]const transcript.Message {
    var made: transcript.Messages = .{ .arena = arena };

    for (messages, 0..) |message, index| {
        const follows = index != 0 and messages[index - 1].role == .other;
        const precedes = index + 1 == messages.len or messages[index + 1].role == .speaker;
        const whose: transcript.Role = if (message.role == .system and !(follows and precedes)) .other else message.role;

        for (message.texts) |text| try made.add(whose, text);
    }

    return made.finish();
}

/// What the format remembers of an answer from event to event.
const State = struct {
    /// Consecutive blocks of one kind are one part.
    parts: answer_zig.Parts = .{},
    /// Why the answer stops, which it says before the event that ends it.
    stop: Stop = .none,
    /// The answer has said what its request took.
    counted: bool = false,

    /// An answer says when it ends; one that only stops was cut.
    pub fn cut(state: State) Item {
        _ = state;

        return .{ .failed = .invalid_response };
    }

    pub fn take(state: *State, arena: Allocator, items: *std.ArrayList(Item), event: sse.Event) DecodeError!?Item {
        const data = event.data;

        switch (try sse.kind(Kind, arena, event) orelse return null) {
            .message_start => {
                const told = try sse.json(struct { message: struct { usage: std.json.Value = .null } }, arena, data, sse.lenient);

                try state.count(arena, items, told.message.usage);
            },
            .content_block_start => {
                const told = try sse.json(struct { content_block: Piece }, arena, data, sse.lenient);

                try state.add(arena, items, told.content_block);
            },
            .content_block_delta => {
                const told = try sse.json(struct { delta: Piece }, arena, data, sse.lenient);

                try state.add(arena, items, told.delta);
            },
            .message_delta => {
                const told = try sse.json(struct {
                    delta: struct { stop_reason: ?[]const u8 = null },
                    usage: std.json.Value = .null,
                }, arena, data, sse.lenient);

                // A server that speaks this API for another provider learns
                // the input only as the answer ends.
                try state.count(arena, items, told.usage);

                if (told.delta.stop_reason) |reason| state.stop = std.meta.stringToEnum(Stop, reason) orelse .unknown;
            },
            .message_stop => return state.stop.item(),
            .@"error" => {
                const told = try sse.json(struct { @"error": Fault = .{} }, arena, data, sse.lenient);

                return fault_zig.broken(told.@"error");
            },
            .content_block_stop, .ping => {},
        }

        return null;
    }

    /// Reports what the request held, once: what the provider read anew,
    /// wrote to its cache, and read from it. A count that is not one adds
    /// nothing.
    fn count(state: *State, arena: Allocator, items: *std.ArrayList(Item), usage: std.json.Value) Allocator.Error!void {
        if (state.counted) return;

        var input: u64 = 0;

        for ([_][]const u8{ "input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens" }) |name| {
            input +|= answer_zig.count(usage, name) orelse 0;
        }

        if (input == 0) return;

        state.counted = true;

        try items.append(arena, .{ .input = input });
    }

    /// Adds the text of a piece to the part of its kind.
    fn add(state: *State, arena: Allocator, items: *std.ArrayList(Item), piece: Piece) DecodeError!void {
        const kind: answer_zig.Parts.Kind, const text = switch (std.meta.stringToEnum(Piece.Type, piece.type) orelse return) {
            .text, .text_delta => .{ .reply, piece.text orelse return },
            .thinking, .thinking_delta => .{ .thought, piece.thinking orelse return },
        };

        try state.parts.add(arena, items, kind, text);
    }
};

const Stop = enum {
    none,
    end_turn,
    max_tokens,
    model_context_window_exceeded,
    pause_turn,
    refusal,
    stop_sequence,
    tool_use,
    unknown,

    fn item(stop: Stop) Item {
        return switch (stop) {
            .end_turn, .stop_sequence => .finished,
            .max_tokens => .truncated,
            .refusal => .{ .failed = .refused },
            .model_context_window_exceeded => .{ .failed = .context_overflow },
            // A request holds no tool, and an answer names its reason.
            .none, .pause_turn, .tool_use, .unknown => .{ .failed = .invalid_response },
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

const Fault = struct {
    type: []const u8 = "",
    /// What the provider says of the fault, which is shown as it is.
    message: std.json.Value = .null,

    const Type = enum {
        api_error,
        authentication_error,
        billing_error,
        conflict_error,
        invalid_request_error,
        not_found_error,
        overloaded_error,
        permission_error,
        rate_limit_error,
        request_too_large,
        timeout_error,
    };

    /// Null for a type the format does not know.
    pub fn category(fault: Fault) ?Category {
        return switch (std.meta.stringToEnum(Type, fault.type) orelse return null) {
            .conflict_error, .invalid_request_error, .not_found_error, .request_too_large => .invalid_request,
            .authentication_error, .billing_error, .permission_error => .auth,
            .rate_limit_error => .rate_limited,
            .api_error, .overloaded_error, .timeout_error => .unavailable,
        };
    }
};

const testing = std.testing;

const ann = transcript.sample.ann;
const bo = transcript.sample.bo;
const asked = transcript.sample.asked;
const began = transcript.sample.began;
const said = transcript.sample.said;

/// A turn of Bo that begins with a thought.
const thoughtful: effects.Request.Turn = .{ .node = transcript.sample.some_node, .author = bo, .name = "Bo", .parts = &.{
    .{ .visibility = .{ .only = &.{bo} }, .content = .{ .text = "She is early." } },
    .{ .visibility = .all, .content = .{ .text = "Good \"morning\"." } },
} };

test "a request becomes the body of a call that names how its key travels" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const call = try format.encode(arena.allocator(), .{ .model = "a-model" }, asked(bo, &.{
        said(ann, "Hello."),
        thoughtful,
        said(ann, "You are early."),
    }));

    try testing.expectEqualStrings("/v1/messages", call.path);
    try testing.expectEqualStrings("x-api-key", call.key.?.header);
    try testing.expectEqualStrings("", call.key.?.prefix);
    try testing.expectEqual(2, call.headers.len);
    try testing.expectEqualStrings("anthropic-version", call.headers[0].name);
    try testing.expectEqualStrings("2026-10-21", call.headers[0].value);

    try testing.expectEqualStrings(
        "{\"model\":\"a-model\",\"max_tokens\":512,\"stream\":true,\"messages\":[" ++
            "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"Hello.\"}]}," ++
            "{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"Good \\\"morning\\\".\"}]}," ++
            "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"You are early.\"}]}]}",
        call.body,
    );
}

test "a system text goes before the messages, and what stands among them is a turn of another or a message of its own" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const plain = try format.encode(arena.allocator(), .{ .model = "m" }, transcript.sample.full);

    // The API refuses the parameters by which a model chooses its words,
    // and a stop of whitespace alone.
    try testing.expectEqualStrings(
        "{\"model\":\"m\",\"max_tokens\":512,\"stream\":true,\"system\":\"Bo is tall.\\n\\nAnn is early.\",\"messages\":[" ++
            "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"It begins.\"},{\"type\":\"text\",\"text\":\"Hello.\"}]}," ++
            "{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"Yes?\"}]}," ++
            "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"It rains.\"},{\"type\":\"text\",\"text\":\"Bo?\"},{\"type\":\"text\",\"text\":\"Be brief.\"}]}]," ++
            "\"stop_sequences\":[\"\\nAnn:\"]}",
        plain.body,
    );

    // The text that stands before the last turn follows a reply, where the
    // API takes no system text.
    const inside = try format.encode(arena.allocator(), .{ .model = "m", .quirks = .{ .system_inside = true, .sampling = true } }, transcript.sample.full);

    try testing.expectStringEndsWith(
        inside.body,
        "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"It rains.\"},{\"type\":\"text\",\"text\":\"Bo?\"}]}," ++
            "{\"role\":\"system\",\"content\":[{\"type\":\"text\",\"text\":\"Be brief.\"}]}]," ++
            "\"stop_sequences\":[\"\\nAnn:\"],\"temperature\":0.7,\"top_p\":0.95,\"top_k\":40}",
    );
}

test "a system text stays one only after a turn of another, and before a reply or at the end" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const cases = [_]struct { []const transcript.Role, []const transcript.Role }{
        .{ &.{ .other, .system }, &.{ .other, .system } },
        .{ &.{ .other, .system, .speaker }, &.{ .other, .system, .speaker } },
        .{ &.{ .other, .system, .other }, &.{.other} },
        .{ &.{ .speaker, .system }, &.{ .speaker, .other } },
        .{ &.{ .system, .speaker }, &.{ .other, .speaker } },
        .{ &.{ .system, .other, .system }, &.{ .other, .system } },
        .{ &.{ .other, .speaker, .system, .other, .system }, &.{ .other, .speaker, .other, .system } },
    };

    for (cases, 0..) |case, number| {
        errdefer std.debug.print("case {d}\n", .{number});

        const given, const expected = case;
        const messages = try arena.allocator().alloc(transcript.Message, given.len);

        for (given, messages) |whose, *message| message.* = .{ .role = whose, .texts = &.{"a"} };

        const made = try settled(arena.allocator(), messages);

        var texts: usize = 0;

        try testing.expectEqual(expected.len, made.len);

        for (expected, made) |whose, message| {
            try testing.expectEqual(whose, message.role);

            texts += message.texts.len;
        }

        try testing.expectEqual(given.len, texts);
    }
}

test "a request that ends with a reply of the speaker is closed, unless the endpoint continues a reply cut short" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const closed = try format.encode(arena.allocator(), .{ .model = "m" }, asked(bo, &.{said(bo, "Good mor")}));
    const open = try format.encode(arena.allocator(), .{ .model = "m", .quirks = .{ .prefill = true } }, asked(bo, &.{began(bo, "Good mor")}));

    try testing.expectStringEndsWith(closed.body, "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"" ++
        transcript.closing ++ "\"}]}]}");

    try testing.expectStringEndsWith(open.body, "{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"Good mor\"}]}]}");
}

/// An answer as the documentation of the provider writes one: a thought
/// with its signature, then the reply in two deltas.
const answer =
    \\event: message_start
    \\data: {"type":"message_start","message":{"id":"msg_1","type":"message","role":"assistant","content":[],"model":"a-model","stop_reason":null,"stop_sequence":null,"usage":{"input_tokens":25,"cache_creation_input_tokens":0,"cache_read_input_tokens":100,"output_tokens":1}}}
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

const answer_items = [_]Item{
    .{ .input = 125 },
    .{ .delta = .{ .part = 0, .hidden = true, .text = "She is early." } },
    .{ .delta = .{ .part = 1, .hidden = false, .text = "Good " } },
    .{ .delta = .{ .part = 1, .hidden = false, .text = "\"morning\"." } },
    .finished,
};

test "an answer decodes into its items, cut anywhere" {
    try effects.format.check.expectItems(format, &answer_items, answer);
}

/// An answer of one delta that stops for `reason`, written as JSON.
fn stopping(comptime reason: []const u8) []const u8 {
    return "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"Good mor\"}}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":" ++ reason ++ "}}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
}

test "an answer ends as the reason of its stop says" {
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

        try effects.format.check.expectItems(format, &.{ .{ .delta = .{ .part = 0, .hidden = false, .text = "Good mor" } }, expected }, text);
    }
}

test "blocks of one kind are one part, and a block of another kind opens the next" {
    try effects.format.check.expectItems(format, &.{
        .{ .delta = .{ .part = 0, .hidden = false, .text = "One" } },
        .{ .delta = .{ .part = 0, .hidden = false, .text = " two." } },
        .{ .delta = .{ .part = 1, .hidden = true, .text = "Three?" } },
        .{ .delta = .{ .part = 2, .hidden = false, .text = "Three." } },
    },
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
}

test "an answer says its input once it counts any, and nothing after its end" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const silent = try format.decode(arena.allocator(), "",
        \\data: {"type":"message_start","message":{"usage":{"input_tokens":0,"cache_creation_input_tokens":null}}}
        \\
        \\data: {"type":"message_start","message":{}}
        \\
        \\data: {"type":"message_start","message":{"usage":{"input_tokens":-1,"cache_read_input_tokens":"many"}}}
        \\
        \\data: {"type":"message_delta","delta":{},"usage":7}
        \\
        \\data: {"type":"an event of tomorrow","delta":7}
        \\
        \\event: tomorrow
        \\data: [DONE]
        \\
        \\data: not JSON
        \\
        \\data: {"type":7}
        \\
        \\
    );

    try testing.expectEqual(0, silent.items.len);

    // An answer that counts nothing at its start may count as it ends,
    // and one that counted at its start says so no second time.
    const late = try effects.format.check.read(arena.allocator(), format, &.{
        \\data: {"type":"message_start","message":{"usage":{"input_tokens":0,"cache_read_input_tokens":null}}}
        \\
        \\data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"input_tokens":47,"cache_read_input_tokens":0}}
        \\
        \\data: {"type":"message_delta","delta":{},"usage":{"input_tokens":48}}
        \\
        \\data: {"type":"message_delta","delta":{},"usage":null}
        \\
        \\data: {"type":"message_stop"}
        \\
        \\
    });

    try testing.expectEqualDeep(&[_]Item{ .{ .input = 47 }, .finished }, late);

    const ended = try effects.format.check.read(arena.allocator(), format, &.{
        comptime stopping("\"end_turn\"") ++ stopping("\"max_tokens\""),
        stopping("\"max_tokens\""),
    });

    try testing.expectEqual(2, ended.len);
    try testing.expectEqual(.finished, ended[1]);
}

test "an answer whose stream stops before the event that ends it was cut" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const whole = stopping("\"end_turn\"");
    const stopped = try effects.format.check.readAll(arena.allocator(), format, &.{whole[0 .. whole.len - 2]});

    try testing.expectEqual(2, stopped.len);
    try testing.expectEqualStrings("Good mor", stopped[0].delta.text);
    try testing.expectEqual(.invalid_response, stopped[1].failed.category);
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

        const body = try arena.allocator().print(
            "{{\"type\":\"error\",\"error\":{{\"type\":\"{s}\",\"message\":\"No.\"}},\"request_id\":\"req_1\"}}",
            .{fault},
        );

        const event = try std.mem.concat(arena.allocator(), u8, &.{ "event: error\ndata: ", body, "\n\n" });
        const decoded = try format.decode(arena.allocator(), "", event);

        try testing.expectEqual(expected, format.refuse(arena.allocator(), status, body).category);
        try testing.expectEqual(1, decoded.items.len);
        try testing.expectEqual(expected, decoded.items[0].failed.category);
    }
}

test "a fault carries the words of the provider, and nothing else of its body" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const long = "prompt is too long: 232524 tokens > 200000 maximum";
    const body = "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"" ++ long ++ "\"},\"request_id\":\"req_1\"}";

    try testing.expectEqualDeep(Item.Fault{ .category = .invalid_request, .message = long }, format.refuse(arena.allocator(), 400, body));

    const decoded = try format.decode(arena.allocator(), "", "event: error\ndata: {\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}\n\n");

    try testing.expectEqualDeep(Item{ .failed = .{ .category = .unavailable, .message = "Overloaded" } }, decoded.items[0]);

    // A body that is no fault says nothing, and neither does a message
    // that is no text.
    try testing.expectEqualDeep(Item.Fault.auth, format.refuse(arena.allocator(), 401, "Unauthorized"));
    try testing.expectEqualDeep(Item.Fault.rate_limited, format.refuse(arena.allocator(), 429, "{\"error\":{\"type\":\"rate_limit_error\",\"message\":429}}"));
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
        try testing.expectEqual(.auth, format.refuse(arena.allocator(), 401, body).category);
        try testing.expectEqual(.unavailable, format.refuse(arena.allocator(), 502, body).category);
    }

    const decoded = try format.decode(arena.allocator(), "", "data: {\"type\":\"error\",\"error\":{\"type\":\"a fault of tomorrow\"}}\n\n");

    try testing.expectEqual(.unavailable, decoded.items[0].failed.category);
}

test "an event that is not what its type says is malformed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    try effects.format.check.expectMalformed(format, &.{
        "event: message_start\ndata: not JSON\n\n",
        "event: ping\ndata: {}\n\n",
        "data: {\"type\":\"message_start\"}\n\n",
        "data: {\"type\":\"content_block_delta\"}\n\n",
        "data: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":7}}\n\n",
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":7}}\n\n",
        "data: {\"type\":\"error\",\"error\":7}\n\n",
    });

    // What the format carries is its own, and anything else is not it.
    try testing.expectError(error.Malformed, format.decode(arena.allocator(), "data: {}", "\n\n"));
    try testing.expectError(error.Malformed, format.decode(arena.allocator(), "{\"stop\":\"tomorrow\"}", "\n\n"));
}

test "decoding arbitrary bytes does not crash, and a cut does not change the items" {
    try testing.fuzz(format, effects.format.check.fuzz, .{ .corpus = &.{effects.format.check.seed(answer, answer.len / 3)} });
}
