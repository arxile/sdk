// SPDX-License-Identifier: MPL-2.0

//! The wire format of the Gemini API of Google, in its stateless form. A
//! request is the body of `POST /models/{model}:streamGenerateContent`
//! under the address of the endpoint, and its answer is an event stream of
//! chunks that ends without a marker: the last chunk says why the answer
//! stops.

const std = @import("std");
const effects = @import("effects");

const answer_zig = @import("../answer.zig");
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
    contents: []const Content,
    generationConfig: struct { maxOutputTokens: u32 },

    const Content = struct {
        role: enum { user, model },
        parts: []const Part,
    };

    const Part = struct {
        text: []const u8,
    };
};

fn encode(arena: Allocator, target: effects.format.Target, request: effects.Request.Generate) Allocator.Error!Call {
    const turns = try transcript.messages(arena, target.prefill, request);
    const contents = try arena.alloc(Body.Content, turns.len);

    for (turns, contents) |turn, *content| {
        const parts = try arena.alloc(Body.Part, turn.texts.len);

        for (turn.texts, parts) |text, *part| part.* = .{ .text = text };

        content.* = .{
            .role = switch (turn.role) {
                .speaker => .model,
                .other => .user,
            },
            .parts = parts,
        };
    }

    const body = try std.json.Stringify.valueAlloc(arena, Body{
        .contents = contents,
        .generationConfig = .{ .maxOutputTokens = request.reply },
    }, .{});

    return .{
        .path = try path(arena, target.model),
        .headers = &headers,
        // The key travels in a header and never in the address, which a
        // server and everything before it may write down.
        .key = .{ .header = "x-goog-api-key" },
        .body = body,
    };
}

/// The path of a call for a model. The name of the model is a part of it,
/// so a byte that means something to an address is written as its code.
fn path(arena: Allocator, model: []const u8) Allocator.Error![]const u8 {
    var written: std.Io.Writer.Allocating = .init(arena);
    const writer = &written.writer;

    // The writer fails only when its allocator does.
    writer.writeAll("/models/") catch return error.OutOfMemory;

    for (model) |byte| {
        const plain = std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '.' or byte == '_';

        if (plain) {
            writer.writeByte(byte) catch return error.OutOfMemory;
        } else {
            writer.print("%{X:0>2}", .{byte}) catch return error.OutOfMemory;
        }
    }

    writer.writeAll(":streamGenerateContent?alt=sse") catch return error.OutOfMemory;

    return writer.buffered();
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

        // A fault in the middle of an answer is one of the provider, unless
        // it says otherwise.
        if (chunk.@"error") |fault| return .{ .failed = fault.told(.unavailable) };

        if (answer_zig.count(chunk.usageMetadata, "promptTokenCount")) |input| count: {
            // A chunk that does not count yet says zero, which is no report.
            if (state.counted or input == 0) break :count;

            try items.append(arena, .{ .input = input });

            state.counted = true;
        }

        if (chunk.promptFeedback) |feedback| {
            if (feedback.blockReason != null) return .{ .failed = .refused };
        }

        // A request asks for one reply.
        if (chunk.candidates.len == 0) return null;

        const candidate = chunk.candidates[0];

        if (candidate.content) |content| {
            for (content.parts) |part| {
                if (try state.parts.add(part.thought, part.text orelse continue)) |delta| try items.append(arena, delta);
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
    STOP,
    MAX_TOKENS,
    SAFETY,
    RECITATION,
    LANGUAGE,
    BLOCKLIST,
    PROHIBITED_CONTENT,
    SPII,
    IMAGE_SAFETY,
    IMAGE_PROHIBITED_CONTENT,
    IMAGE_RECITATION,
    OTHER,
    MALFORMED_FUNCTION_CALL,
    UNEXPECTED_TOOL_CALL,
    TOO_MANY_TOOL_CALLS,
    MISSING_THOUGHT_SIGNATURE,
    MALFORMED_RESPONSE,

    /// Null for a reason that ends nothing.
    fn item(stop: Stop) ?Item {
        return switch (stop) {
            .FINISH_REASON_UNSPECIFIED => null,
            .STOP => .finished,
            .MAX_TOKENS => .truncated,
            .SAFETY,
            .RECITATION,
            .LANGUAGE,
            .BLOCKLIST,
            .PROHIBITED_CONTENT,
            .SPII,
            .IMAGE_SAFETY,
            .IMAGE_PROHIBITED_CONTENT,
            .IMAGE_RECITATION,
            => .{ .failed = .refused },
            // A request holds no tool, and the rest say that the provider
            // could not make an answer of what the model wrote.
            .OTHER,
            .MALFORMED_FUNCTION_CALL,
            .UNEXPECTED_TOOL_CALL,
            .TOO_MANY_TOOL_CALLS,
            .MISSING_THOUGHT_SIGNATURE,
            .MALFORMED_RESPONSE,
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

    /// The fault as an answer ends on it, of the kind `otherwise` when it
    /// names none that the format knows.
    fn told(fault: Fault, otherwise: Category) Item.Fault {
        return .{ .category = fault.category() orelse otherwise, .message = answer_zig.words(fault.message) };
    }

    /// The names of a fault, in the two ways the provider writes them,
    /// and the reason by which it tells a key that is none.
    const Name = enum {
        API_KEY_INVALID,
        UNAUTHENTICATED,
        PERMISSION_DENIED,
        RESOURCE_EXHAUSTED,
        INTERNAL,
        UNAVAILABLE,
        DEADLINE_EXCEEDED,
        INVALID_ARGUMENT,
        FAILED_PRECONDITION,
        NOT_FOUND,
        authentication,
        permission_denied,
        payment_required,
        rate_limit_exceeded,
        quota_exceeded,
        api_error,
        service_unavailable,
        deadline_exceeded,
        invalid_request,
        failed_precondition,
        not_found,
        model_not_found,

        fn category(name: Name) Category {
            return switch (name) {
                .API_KEY_INVALID,
                .UNAUTHENTICATED,
                .PERMISSION_DENIED,
                .authentication,
                .permission_denied,
                .payment_required,
                => .auth,
                .RESOURCE_EXHAUSTED, .rate_limit_exceeded, .quota_exceeded => .rate_limited,
                .INTERNAL,
                .UNAVAILABLE,
                .DEADLINE_EXCEEDED,
                .api_error,
                .service_unavailable,
                .deadline_exceeded,
                => .unavailable,
                .INVALID_ARGUMENT,
                .FAILED_PRECONDITION,
                .NOT_FOUND,
                .invalid_request,
                .failed_precondition,
                .not_found,
                .model_not_found,
                => .invalid_request,
            };
        }
    };

    /// Null for a fault that says nothing the format knows. A reason comes
    /// first, since it tells a key that is none from a request that is
    /// wrong, which share a name and a status.
    fn category(fault: Fault) ?Category {
        for (fault.details) |detail| {
            const name = std.meta.stringToEnum(Name, detail.reason orelse continue) orelse continue;

            return name.category();
        }

        const code: ?[]const u8 = switch (fault.code) {
            .string => |name| name,
            else => null,
        };

        for ([_]?[]const u8{ fault.status, code }) |candidate| {
            const name = std.meta.stringToEnum(Name, candidate orelse continue) orelse continue;

            return name.category();
        }

        return switch (fault.code) {
            .integer => |status| status_zig.category(std.math.cast(u16, status) orelse 0),
            else => null,
        };
    }
};

fn refuse(arena: Allocator, status: u16, body: []const u8) Item.Fault {
    const otherwise = status_zig.category(status);

    const refused = sse.json(struct { @"error": Fault = .{} }, arena, body, sse.lenient) catch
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

test "a request becomes the body of a call whose path names the model" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const call = try format.encode(arena.allocator(), .{ .model = "a-model-2.5_pro" }, asked(&.{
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

test "the name of a model cannot change where a call goes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const call = try format.encode(arena.allocator(), .{ .model = "../a?b#c:d e/\xff" }, asked(&.{said(ann, "Hello.")}));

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

        try expectAnswer(try effects.format.check.read(arena.allocator(), format, &.{ answer[0..cut], answer[cut..] }));
    }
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
        const decoded = try format.decode(arena.allocator(), "", text);

        try testing.expectEqual(@as(usize, 2), decoded.items.len);
        try testing.expectEqualStrings("Good mor", decoded.items[0].delta.text);
        try testing.expectEqualDeep(expected, decoded.items[1]);
    }

    // A reason that names none does not end the answer.
    const going = try format.decode(arena.allocator(), "", comptime stopping("FINISH_REASON_UNSPECIFIED"));

    try testing.expectEqual(@as(usize, 1), going.items.len);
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
        const text = try std.mem.concat(arena.allocator(), u8, &.{ "data: ", data, "\n\n", comptime stopping("STOP") });
        const decoded = try format.decode(arena.allocator(), "", text);

        try testing.expectEqual(@as(usize, 1), decoded.items.len);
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

    try testing.expectEqual(@as(usize, 0), silent.items.len);

    const ended = try effects.format.check.read(arena.allocator(), format, &.{
        comptime stopping("STOP") ++ stopping("MAX_TOKENS"),
        comptime stopping("MAX_TOKENS"),
    });

    try testing.expectEqual(@as(usize, 2), ended.len);
    try testing.expectEqual(.finished, std.meta.activeTag(ended[1]));

    // An answer whose stream stops before it named a reason was cut.
    const stopped = try effects.format.check.readAll(arena.allocator(), format, &.{comptime stopping("FINISH_REASON_UNSPECIFIED")});

    try testing.expectEqual(@as(usize, 2), stopped.len);
    try testing.expectEqual(Category.invalid_response, stopped[1].failed.category);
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
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const malformed = [_][]const u8{
        "data: not JSON\n\n",
        "data: {\"candidates\":7}\n\n",
        "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":7}]}}]}\n\n",
        "data: {\"candidates\":[{\"finishReason\":7}]}\n\n",
        "data: {\"error\":7}\n\n",
    };

    for (malformed) |text| {
        try testing.expectError(error.Malformed, format.decode(arena.allocator(), "", text));
    }
}

test "decoding arbitrary bytes does not crash, and a cut does not change the items" {
    try testing.fuzz(format, effects.format.check.fuzz, .{ .corpus = &.{effects.format.check.seed(answer, answer.len / 3)} });
}
