// SPDX-License-Identifier: MPL-2.0

//! The wire format of the Gemini API of Google, in its stateless form. A
//! request is the body of `POST /models/{model}:streamGenerateContent`
//! under the address of the endpoint, and its answer is an event stream of
//! chunks that ends without a marker: the last chunk says why the answer
//! stops.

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
const Fraction = transcript.Fraction;
const Item = effects.Item;

pub const format: effects.format.Format = .{
    .name = "generate_content",
    .measure = transcript.measure,
    .encode = encode,
    .frame = sse.frame,
    .decode = sse.Reader(State).decode,
    .end = sse.Reader(State).end,
    .refuse = fault_zig.Reader(Fault).refuse,
};

/// The members that are null are left out.
const Body = struct {
    /// The system text, a content that names no role.
    systemInstruction: ?struct { parts: []const Part },
    contents: []const Content,
    generationConfig: struct {
        maxOutputTokens: u32,
        temperature: ?Fraction,
        topP: ?Fraction,
        topK: ?u32,
        frequencyPenalty: ?Fraction,
        presencePenalty: ?Fraction,
        seed: ?i32,
        stopSequences: ?[]const []const u8,
    },

    const Content = struct {
        role: enum { model, user },
        parts: []const Part,
    };

    const Part = struct {
        text: []const u8,
    };
};

fn encode(arena: Allocator, target: effects.format.Target, request: effects.Request.Generate) Allocator.Error!Call {
    var quirks = target.quirks;

    // The API has two roles, and a system text only before them.
    quirks.system_inside = false;

    const written = try transcript.write(arena, quirks, request);
    const contents = try arena.alloc(Body.Content, written.messages.len);
    const parameters = request.parameters;

    for (written.messages, contents) |turn, *content| {
        const parts = try arena.alloc(Body.Part, turn.texts.len);

        for (turn.texts, parts) |text, *part| part.* = .{ .text = text };

        content.* = .{
            .role = switch (turn.role) {
                .speaker => .model,
                .other => .user,
                .system => unreachable,
            },
            .parts = parts,
        };
    }

    const body = try std.json.Stringify.valueAlloc(arena, Body{
        .systemInstruction = if (written.system) |system| .{ .parts = try arena.dupe(Body.Part, &.{.{ .text = system }}) } else null,
        .contents = contents,
        .generationConfig = .{
            .maxOutputTokens = request.reply,
            .temperature = .of(parameters.temperature),
            .topP = .of(parameters.top_p),
            .topK = parameters.top_k,
            .frequencyPenalty = .of(parameters.frequency_penalty),
            .presencePenalty = .of(parameters.presence_penalty),
            // The API takes a seed of 32 bits, and any part of a longer one
            // tells it from another as well.
            .seed = if (parameters.seed) |seed| @bitCast(@as(u32, @truncate(seed))) else null,
            .stopSequences = if (parameters.stop.len == 0) null else parameters.stop,
        },
    }, .{ .emit_null_optional_fields = false });

    return .{
        .path = try path(arena, target.model),
        .headers = &.{.json},
        // The key travels in a header and never in the address, which a
        // server and everything before it may write down.
        .key = .{ .header = "x-goog-api-key" },
        .body = body,
        .resumes = written.resumes,
    };
}

/// The path of a call for a model. The name of the model is a part of it,
/// so a byte that means something to an address is written as its code.
fn path(arena: Allocator, model: []const u8) Allocator.Error![]const u8 {
    var written: std.Io.Writer.Allocating = .init(arena);
    const writer = &written.writer;

    // The writer fails only when its allocator does.
    writer.writeAll("/models/") catch return error.OutOfMemory;
    std.Uri.Component.percentEncode(writer, model, plain) catch return error.OutOfMemory;
    writer.writeAll(":streamGenerateContent?alt=sse") catch return error.OutOfMemory;

    return writer.buffered();
}

fn plain(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '.' or byte == '_';
}

/// What the format remembers of an answer from event to event.
const State = struct {
    parts: answer_zig.Parts = .{},
    /// The answer has said what its request took, which every chunk may
    /// say again.
    counted: bool = false,

    /// An answer names the reason of its stop; one that only stops was cut.
    pub fn cut(state: State) Item {
        _ = state;

        return .{ .failed = .invalid_response };
    }

    pub fn take(state: *State, arena: Allocator, items: *std.ArrayList(Item), event: sse.Event) DecodeError!?Item {
        const chunk = try sse.json(Chunk, arena, event.data, sse.lenient);

        if (chunk.@"error") |fault| return fault_zig.broken(fault);

        if (!state.counted) {
            if (answer_zig.count(chunk.usageMetadata, "promptTokenCount")) |input| {
                try items.append(arena, .{ .input = input });

                state.counted = true;
            }
        }

        if (chunk.promptFeedback) |feedback| {
            if (feedback.blockReason != null) return .{ .failed = .refused };
        }

        // A request asks for one reply.
        if (chunk.candidates.len == 0) return null;

        const candidate = chunk.candidates[0];

        if (candidate.content) |content| {
            for (content.parts) |part| {
                try state.parts.add(arena, items, if (part.thought) .thought else .reply, part.text orelse continue);
            }
        }

        const reason = candidate.finishReason orelse return null;
        const stop = std.meta.stringToEnum(Stop, reason) orelse return .{ .failed = .invalid_response };

        return stop.item();
    }
};

const Chunk = struct {
    candidates: []const Candidate = &.{},
    /// Set when the provider refused the request itself, and then alone.
    promptFeedback: ?struct { blockReason: ?[]const u8 = null } = null,
    /// Read as any value: a count that is not one is no report.
    usageMetadata: std.json.Value = .null,
    /// A fault in the middle of an answer.
    @"error": ?Fault = null,

    const Candidate = struct {
        content: ?struct { parts: []const Part = &.{} } = null,
        finishReason: ?[]const u8 = null,
    };

    const Part = struct {
        text: ?[]const u8 = null,
        /// The part is a thought of the model.
        thought: bool = false,
    };
};

/// Why an answer stops. A reason that the format does not know is one of
/// the provider that it cannot read.
const Stop = enum {
    FINISH_REASON_UNSPECIFIED,
    BLOCKLIST,
    IMAGE_PROHIBITED_CONTENT,
    IMAGE_RECITATION,
    IMAGE_SAFETY,
    LANGUAGE,
    MALFORMED_FUNCTION_CALL,
    MALFORMED_RESPONSE,
    MAX_TOKENS,
    MISSING_THOUGHT_SIGNATURE,
    OTHER,
    PROHIBITED_CONTENT,
    RECITATION,
    SAFETY,
    SPII,
    STOP,
    TOO_MANY_TOOL_CALLS,
    UNEXPECTED_TOOL_CALL,

    /// Null for a reason that ends nothing.
    fn item(stop: Stop) ?Item {
        return switch (stop) {
            .FINISH_REASON_UNSPECIFIED => null,
            .STOP => .finished,
            .MAX_TOKENS => .truncated,
            .BLOCKLIST,
            .IMAGE_PROHIBITED_CONTENT,
            .IMAGE_RECITATION,
            .IMAGE_SAFETY,
            .LANGUAGE,
            .PROHIBITED_CONTENT,
            .RECITATION,
            .SAFETY,
            .SPII,
            => .{ .failed = .refused },
            // A request holds no tool, and the rest say that the provider
            // could not make an answer of what the model wrote.
            .MALFORMED_FUNCTION_CALL,
            .MALFORMED_RESPONSE,
            .MISSING_THOUGHT_SIGNATURE,
            .OTHER,
            .TOO_MANY_TOOL_CALLS,
            .UNEXPECTED_TOOL_CALL,
            => .{ .failed = .invalid_response },
        };
    }
};

const Fault = struct {
    /// The status of an HTTP answer, or the name of the fault at a newer
    /// server.
    code: std.json.Value = .null,
    /// The name of the fault where `code` is a status.
    status: ?[]const u8 = null,
    details: []const struct { reason: ?[]const u8 = null } = &.{},
    /// What the provider says of the fault, which is shown as it is.
    message: std.json.Value = .null,

    /// The names of a fault, in the two ways the provider writes them,
    /// and the reason by which it tells a key that is none.
    const Name = enum {
        API_KEY_INVALID,
        DEADLINE_EXCEEDED,
        FAILED_PRECONDITION,
        INTERNAL,
        INVALID_ARGUMENT,
        NOT_FOUND,
        PERMISSION_DENIED,
        RESOURCE_EXHAUSTED,
        UNAUTHENTICATED,
        UNAVAILABLE,

        api_error,
        authentication,
        deadline_exceeded,
        failed_precondition,
        invalid_request,
        model_not_found,
        not_found,
        payment_required,
        permission_denied,
        quota_exceeded,
        rate_limit_exceeded,
        service_unavailable,

        /// Null for no name, and for one the format does not know.
        fn category(text: ?[]const u8) ?Category {
            return switch (std.meta.stringToEnum(Name, text orelse return null) orelse return null) {
                .API_KEY_INVALID,
                .PERMISSION_DENIED,
                .UNAUTHENTICATED,
                .authentication,
                .payment_required,
                .permission_denied,
                => .auth,
                .RESOURCE_EXHAUSTED, .quota_exceeded, .rate_limit_exceeded => .rate_limited,
                .DEADLINE_EXCEEDED,
                .INTERNAL,
                .UNAVAILABLE,
                .api_error,
                .deadline_exceeded,
                .service_unavailable,
                => .unavailable,
                .FAILED_PRECONDITION,
                .INVALID_ARGUMENT,
                .NOT_FOUND,
                .failed_precondition,
                .invalid_request,
                .model_not_found,
                .not_found,
                => .invalid_request,
            };
        }
    };

    /// Null for a fault that says nothing the format knows. A reason comes
    /// first, since it tells a key that is none from a request that is
    /// wrong, which share a name and a status.
    pub fn category(fault: Fault) ?Category {
        for (fault.details) |detail| {
            if (Name.category(detail.reason)) |told| return told;
        }

        return Name.category(fault.status) orelse
            Name.category(fault_zig.named(fault.code)) orelse
            fault_zig.coded(fault.code);
    }
};

const testing = std.testing;

const ann = transcript.sample.ann;
const bo = transcript.sample.bo;
const asked = transcript.sample.asked;
const began = transcript.sample.began;
const said = transcript.sample.said;

test "a request becomes the body of a call whose path names the model" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const call = try format.encode(arena.allocator(), .{ .model = "a-model-2.5_pro" }, asked(bo, &.{
        said(ann, "Hello."),
        said(ann, "Are you there?"),
        said(bo, "Good \"morning\"."),
        said(ann, "You are early."),
    }));

    try testing.expectEqualStrings("/models/a-model-2.5_pro:streamGenerateContent?alt=sse", call.path);
    try testing.expectEqualStrings("x-goog-api-key", call.key.?.header);
    try testing.expectEqualStrings("", call.key.?.prefix);

    try testing.expectEqualStrings(
        "{\"contents\":[" ++
            "{\"role\":\"user\",\"parts\":[{\"text\":\"Hello.\"},{\"text\":\"Are you there?\"}]}," ++
            "{\"role\":\"model\",\"parts\":[{\"text\":\"Good \\\"morning\\\".\"}]}," ++
            "{\"role\":\"user\",\"parts\":[{\"text\":\"You are early.\"}]}]," ++
            "\"generationConfig\":{\"maxOutputTokens\":512}}",
        call.body,
    );
}

test "a system text is the instruction of the system, and none stands among the turns" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const expected = "{\"systemInstruction\":{\"parts\":[{\"text\":\"Bo is tall.\\n\\nAnn is early.\"}]},\"contents\":[" ++
        "{\"role\":\"user\",\"parts\":[{\"text\":\"It begins.\"},{\"text\":\"Hello.\"}]}," ++
        "{\"role\":\"model\",\"parts\":[{\"text\":\"Yes?\"}]}," ++
        "{\"role\":\"user\",\"parts\":[{\"text\":\"It rains.\"},{\"text\":\"Bo?\"},{\"text\":\"Be brief.\"}]}]," ++
        "\"generationConfig\":{\"maxOutputTokens\":512,\"temperature\":0.7,\"topP\":0.95,\"topK\":40," ++
        "\"frequencyPenalty\":-0.5,\"presencePenalty\":0.25,\"seed\":-1,\"stopSequences\":[\"\\n\\n\",\"\\nAnn:\"]}}";

    // Whatever is said of the endpoint, the API has no such turn.
    for ([_]bool{ false, true }) |inside| {
        const call = try format.encode(arena.allocator(), .{ .model = "m", .quirks = .{ .system_inside = inside } }, transcript.sample.full);

        try testing.expectEqualStrings(expected, call.body);
    }
}

test "a request that ends with a reply of the speaker is closed, unless the endpoint continues a reply cut short" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const closed = try format.encode(arena.allocator(), .{ .model = "m" }, asked(bo, &.{said(bo, "Good mor")}));
    const open = try format.encode(arena.allocator(), .{ .model = "m", .quirks = .{ .prefill = true } }, asked(bo, &.{began(bo, "Good mor")}));

    try testing.expectStringStartsWith(closed.body, "{\"contents\":[{\"role\":\"model\",\"parts\":[{\"text\":\"Good mor\"}]}," ++
        "{\"role\":\"user\",\"parts\":[{\"text\":\"" ++ transcript.closing ++ "\"}]}],");

    try testing.expectStringStartsWith(open.body, "{\"contents\":[{\"role\":\"model\",\"parts\":[{\"text\":\"Good mor\"}]}],");
}

test "the name of a model cannot change where a call goes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const call = try format.encode(arena.allocator(), .{ .model = "../a?b#c:d e/\xff" }, asked(bo, &.{said(ann, "Hello.")}));

    try testing.expectEqualStrings(
        "/models/..%2Fa%3Fb%23c%3Ad%20e%2F%FF:streamGenerateContent?alt=sse",
        call.path,
    );
}

/// An answer as the provider writes one: a thought, the reply in two
/// chunks, and in the last of them why it stops and what the request took.
const answer =
    \\data: {"candidates":[{"content":{"parts":[{"text":"She is early.","thought":true}],"role":"model"},"index":0}],"usageMetadata":{"promptTokenCount":125,"totalTokenCount":125},"modelVersion":"a-model"}
    \\
    \\data: {"candidates":[{"content":{"parts":[{"text":"Good "}],"role":"model"},"index":0}],"usageMetadata":{"promptTokenCount":125,"candidatesTokenCount":1,"totalTokenCount":126}}
    \\
    \\data: {"candidates":[{"content":{"parts":[{"text":"\"morning\"."},{"text":"","thoughtSignature":"EqQBCgIYAhIM"}],"role":"model"},"finishReason":"STOP","index":0}],"usageMetadata":{"promptTokenCount":125,"candidatesTokenCount":4,"thoughtsTokenCount":3,"totalTokenCount":132}}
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

/// An answer of one chunk that stops for `reason`.
fn stopping(comptime reason: []const u8) []const u8 {
    return "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"Good mor\"}]},\"finishReason\":\"" ++ reason ++ "\"}]}\n\n";
}

test "an answer ends as the reason of its stop says" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const cases = [_]struct { []const u8, Item }{
        .{ stopping("STOP"), .finished },
        .{ stopping("MAX_TOKENS"), .truncated },
        .{ stopping("SAFETY"), .{ .failed = .refused } },
        .{ stopping("RECITATION"), .{ .failed = .refused } },
        .{ stopping("PROHIBITED_CONTENT"), .{ .failed = .refused } },
        .{ stopping("BLOCKLIST"), .{ .failed = .refused } },
        .{ stopping("SPII"), .{ .failed = .refused } },
        .{ stopping("OTHER"), .{ .failed = .invalid_response } },
        .{ stopping("MALFORMED_FUNCTION_CALL"), .{ .failed = .invalid_response } },
        .{ stopping("A_REASON_OF_TOMORROW"), .{ .failed = .invalid_response } },
    };

    for (cases) |case| {
        const text, const expected = case;

        try effects.format.check.expectItems(format, &.{ .{ .delta = .{ .part = 0, .hidden = false, .text = "Good mor" } }, expected }, text);
    }

    // A reason that names none does not end the answer.
    const going = try format.decode(arena.allocator(), "", stopping("FINISH_REASON_UNSPECIFIED"));

    try testing.expectEqual(1, going.items.len);
}

test "a request that the provider refused whole, and a fault in the middle of an answer, end it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const cases = [_]struct { []const u8, Category }{
        .{ "{\"promptFeedback\":{\"blockReason\":\"SAFETY\"},\"usageMetadata\":{\"promptTokenCount\":0}}", .refused },
        .{ "{\"error\":{\"code\":429,\"message\":\"Slow down.\",\"status\":\"RESOURCE_EXHAUSTED\"}}", .rate_limited },
        .{ "{\"error\":{\"code\":503,\"message\":\"Busy.\",\"status\":\"UNAVAILABLE\"}}", .unavailable },
        .{ "{\"error\":{\"code\":\"a name of tomorrow\",\"message\":\"Something broke.\"}}", .unavailable },
        .{ "{\"error\":{\"code\":\"quota_exceeded\",\"message\":\"Slow down.\"}}", .rate_limited },
        .{ "{\"error\":{\"message\":\"No.\",\"status\":\"PERMISSION_DENIED\"}}", .auth },
    };

    for (cases) |case| {
        const data, const expected = case;
        const text = try std.mem.concat(arena.allocator(), u8, &.{ "data: ", data, "\n\n", stopping("STOP") });
        const decoded = try format.decode(arena.allocator(), "", text);

        try testing.expectEqual(1, decoded.items.len);
        try testing.expectEqual(expected, decoded.items[0].failed.category);
    }
}

test "an answer says its input once, and nothing after its end" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const silent = try format.decode(arena.allocator(), "",
        \\data: {"usageMetadata":{"promptTokenCount":0}}
        \\
        \\data: {"candidates":[],"usageMetadata":{}}
        \\
        \\data: {"usageMetadata":{"promptTokenCount":-1}}
        \\
        \\data: {"usageMetadata":7}
        \\
        \\data: {"candidates":[{"content":{"parts":[{"text":""},{"thoughtSignature":"EqQB"},{"inlineData":{}}]}},{"content":{"parts":[{"text":"another reply"}]}}]}
        \\
        \\data: {"promptFeedback":{}}
        \\
        \\
    );

    try testing.expectEqual(0, silent.items.len);

    const ended = try effects.format.check.read(arena.allocator(), format, &.{
        comptime stopping("STOP") ++ stopping("MAX_TOKENS"),
        stopping("MAX_TOKENS"),
    });

    try testing.expectEqual(2, ended.len);
    try testing.expectEqual(.finished, ended[1]);

    // An answer whose stream stops before it named a reason was cut.
    const stopped = try effects.format.check.readAll(arena.allocator(), format, &.{stopping("FINISH_REASON_UNSPECIFIED")});

    try testing.expectEqual(2, stopped.len);
    try testing.expectEqual(.invalid_response, stopped[1].failed.category);
}

test "a fault carries the words of the provider, in place of an answer and in the middle of one" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const body = "{\"error\":{\"code\":429,\"message\":\"Resource has been exhausted.\",\"status\":\"RESOURCE_EXHAUSTED\"}}";

    try testing.expectEqualDeep(Item.Fault{ .category = .rate_limited, .message = "Resource has been exhausted." }, format.refuse(arena.allocator(), 429, body));

    const decoded = try format.decode(arena.allocator(), "", "data: " ++ body ++ "\n\n");

    try testing.expectEqualDeep(Item{ .failed = .{ .category = .rate_limited, .message = "Resource has been exhausted." } }, decoded.items[0]);
    try testing.expectEqualDeep(Item.Fault.unavailable, format.refuse(arena.allocator(), 503, "Service Unavailable"));
}

test "an answer that is no success is told by its reason, its name, or else its status" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const wrong = "{\"error\":{\"code\":400,\"message\":\"Bad request.\",\"status\":\"INVALID_ARGUMENT\"}}";

    // A key that is none comes with the name and the status of a request
    // that is wrong, and only its reason tells the two apart.
    const keyless = "{\"error\":{\"code\":400,\"message\":\"API key not valid.\",\"status\":\"INVALID_ARGUMENT\"," ++
        "\"details\":[{\"@type\":\"type.googleapis.com/google.rpc.ErrorInfo\",\"reason\":\"API_KEY_INVALID\"}]}}";

    const cases = [_]struct { u16, []const u8, Category }{
        .{ 400, wrong, .invalid_request },
        .{ 400, keyless, .auth },
        .{ 429, "{\"error\":{\"code\":429,\"message\":\"Slow down.\",\"status\":\"RESOURCE_EXHAUSTED\"}}", .rate_limited },
        .{ 401, "{\"error\":{\"code\":\"authentication\",\"message\":\"No.\"}}", .auth },
        .{ 500, "{\"error\":{\"code\":\"service_unavailable\",\"message\":\"Busy.\"}}", .unavailable },
        .{ 403, "", .auth },
        .{ 429, "<html>", .rate_limited },
        .{ 503, "{\"error\":7}", .unavailable },
    };

    for (cases) |case| {
        const status, const body, const expected = case;

        try testing.expectEqual(expected, format.refuse(arena.allocator(), status, body).category);
    }
}

test "a chunk that is not what the format reads is malformed" {
    try effects.format.check.expectMalformed(format, &.{
        "data: not JSON\n\n",
        "data: {\"candidates\":7}\n\n",
        "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":7}]}}]}\n\n",
        "data: {\"candidates\":[{\"finishReason\":7}]}\n\n",
        "data: {\"error\":7}\n\n",
    });
}

test "decoding arbitrary bytes does not crash, and a cut does not change the items" {
    try testing.fuzz(format, effects.format.check.fuzz, .{ .corpus = &.{effects.format.check.seed(answer, answer.len / 3)} });
}
