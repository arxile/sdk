// SPDX-License-Identifier: MIT

//! The framing of the protocol: JSON-RPC 2.0. A command is a request, its
//! reply or its failure is a response, and an event is a notification. One
//! message is one JSON value.

const std = @import("std");

const command = @import("message/command.zig");
const event = @import("message/event.zig");
const failure = @import("message/failure.zig");

const Command = command.Command;
const Reply = command.Reply;
const Event = event.Event;
const Failure = failure.Failure;

pub const jsonrpc = "2.0";

/// The id of a request, echoed in its response.
pub const RequestId = union(enum) {
    integer: i64,
    string: []const u8,

    pub fn jsonStringify(request_id: RequestId, jw: *std.json.Stringify) std.json.Stringify.Error!void {
        switch (request_id) {
            inline else => |value| try jw.write(value),
        }
    }
};

pub const Request = struct {
    id: RequestId,
    command: Command,
};

pub const Malformed = error{ ParseError, InvalidRequest, UnknownCommand, InvalidParams };

pub const DecodeError = Malformed || std.mem.Allocator.Error;

/// What a decode learned before it failed, for the response.
pub const Diagnostics = struct {
    id: ?RequestId = null,
};

/// Decodes one request. The result lives in `arena` and keeps no pointer
/// into `line`. Unknown members of the parameters are refused, so that a
/// misspelled one is an error and not a silent default.
pub fn decode(arena: std.mem.Allocator, line: []const u8, diagnostics: *Diagnostics) DecodeError!Request {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.ParseError,
    };

    const object = switch (value) {
        .object => |object| object,
        else => return error.InvalidRequest,
    };

    const request_id: RequestId = switch (object.get("id") orelse return error.InvalidRequest) {
        .integer => |integer| .{ .integer = integer },
        .string => |string| .{ .string = string },
        else => return error.InvalidRequest,
    };

    diagnostics.id = request_id;

    const version = try stringMember(object, "jsonrpc");

    if (!std.mem.eql(u8, version, jsonrpc)) return error.InvalidRequest;

    const method = try stringMember(object, "method");
    const name = std.meta.stringToEnum(command.Name, method) orelse return error.UnknownCommand;

    // The specification lets a request omit its parameters.
    const params: std.json.Value = object.get("params") orelse .{ .object = .empty };

    switch (name) {
        inline else => |tag| {
            const Params = @FieldType(Command, @tagName(tag));

            const parsed = std.json.parseFromValueLeaky(Params, arena, params, .{}) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidParams,
            };

            return .{ .id = request_id, .command = @unionInit(Command, @tagName(tag), parsed) };
        },
    }
}

fn stringMember(object: std.json.ObjectMap, name: []const u8) error{InvalidRequest}![]const u8 {
    return switch (object.get(name) orelse return error.InvalidRequest) {
        .string => |string| string,
        else => error.InvalidRequest,
    };
}

pub fn refusal(err: Malformed) Failure {
    return .{ .code = switch (err) {
        error.ParseError => .parse_error,
        error.InvalidRequest => .invalid_request,
        error.UnknownCommand => .unknown_command,
        error.InvalidParams => .invalid_params,
    } };
}

pub fn encodeReply(writer: *std.Io.Writer, request_id: RequestId, reply: Reply) std.Io.Writer.Error!void {
    var jw: std.json.Stringify = .{ .writer = writer };

    try jw.beginObject();
    try jw.objectField("jsonrpc");
    try jw.write(jsonrpc);
    try jw.objectField("id");
    try jw.write(request_id);
    try jw.objectField("result");

    switch (reply) {
        inline else => |payload| try jw.write(payload),
    }

    try jw.endObject();
}

/// `request_id` is null when the request was too malformed to have one.
pub fn encodeFailure(writer: *std.Io.Writer, request_id: ?RequestId, refused: Failure) std.Io.Writer.Error!void {
    // The data of an error names only what applies to its code.
    var jw: std.json.Stringify = .{ .writer = writer, .options = .{ .emit_null_optional_fields = false } };

    try jw.beginObject();
    try jw.objectField("jsonrpc");
    try jw.write(jsonrpc);
    try jw.objectField("id");

    if (request_id) |present| try jw.write(present) else try jw.write(null);

    try jw.objectField("error");
    try jw.beginObject();
    try jw.objectField("code");
    try jw.write(numericCode(refused.code));
    try jw.objectField("message");
    try jw.write(@tagName(refused.code));
    try jw.objectField("data");
    try jw.write(refused);
    try jw.endObject();
    try jw.endObject();
}

/// The specification reserves the first four numbers for these meanings
/// and the range from -32000 to -32099 for the server's own.
fn numericCode(code: failure.Code) i32 {
    return switch (code) {
        .parse_error => -32700,
        .invalid_request => -32600,
        .unknown_command => -32601,
        .invalid_params => -32602,
        .forbidden => -32001,
        .not_found => -32002,
        .conflict => -32003,
        .busy => -32004,
        .full => -32005,
    };
}

pub fn encodeEvent(writer: *std.Io.Writer, occurred: Event) std.Io.Writer.Error!void {
    var jw: std.json.Stringify = .{ .writer = writer };

    try jw.beginObject();
    try jw.objectField("jsonrpc");
    try jw.write(jsonrpc);
    try jw.objectField("method");
    try jw.write(@tagName(occurred.body));
    try jw.objectField("params");
    try jw.beginObject();
    try jw.objectField("tree");
    try jw.write(occurred.tree);
    try jw.objectField("seq");
    try jw.write(occurred.seq);
    try jw.objectField("data");

    switch (occurred.body) {
        inline else => |payload| try jw.write(payload),
    }

    try jw.endObject();
    try jw.endObject();
}

const testing = std.testing;
const id = @import("id.zig");

const chat_text = "0193a5c0-7e11-7a2b-8f00-00000000c4a7";
const node_text = "0193a5c0-7e11-7a2b-8f00-0000000000de";
const author_text = "0193a5c0-7e11-7a2b-8f00-00000000a074";

fn expectMalformed(expected: Malformed, line: []const u8) !Diagnostics {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var diagnostics: Diagnostics = .{};

    try testing.expectError(expected, decode(arena.allocator(), line, &diagnostics));

    // The id may point into the arena, which ends with this function.
    return .{ .id = if (diagnostics.id) |request_id| switch (request_id) {
        .integer => request_id,
        .string => .{ .string = "" },
    } else null };
}

test "a request decodes into its command" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const line =
        \\{"jsonrpc":"2.0","id":7,"method":"node.append","params":{
    ++ "\"chat\":\"" ++ chat_text ++ "\",\"expect\":\"" ++ node_text ++ "\",\"author\":\"" ++ author_text ++
        \\","parts":[{"visibility":{"only":["
    ++ author_text ++
        \\"]},"content":{"text":"a thought"}},{"visibility":{"all":{}},"content":{"text":"Hello."}}]}}
    ;

    var diagnostics: Diagnostics = .{};

    const request = try decode(arena.allocator(), line, &diagnostics);
    const append = request.command.@"node.append";
    const author: id.ParticipantId = try .fromText(author_text);

    try testing.expectEqual(@as(i64, 7), request.id.integer);
    try testing.expect(append.chat.eql(try .fromText(chat_text)));
    try testing.expect(append.expect.eql(try .fromText(node_text)));
    try testing.expectEqual(@as(usize, 2), append.parts.len);
    try testing.expect(append.parts[0].visibility.only[0].eql(author));
    try testing.expectEqualStrings("a thought", append.parts[0].content.text);
    try testing.expectEqual(.all, std.meta.activeTag(append.parts[1].visibility));
}

test "a request may omit parameters only where none is required" {
    _ = try expectMalformed(error.InvalidParams,
        \\{"jsonrpc":"2.0","id":1,"method":"tree.read"}
    );
}

test "a malformed request is refused by its kind" {
    _ = try expectMalformed(error.ParseError, "{\"jsonrpc\":");
    _ = try expectMalformed(error.InvalidRequest, "[1,2,3]");

    const without_id = try expectMalformed(error.InvalidRequest,
        \\{"jsonrpc":"2.0","method":"hello","params":{}}
    );

    try testing.expectEqual(null, without_id.id);

    _ = try expectMalformed(error.InvalidRequest,
        \\{"jsonrpc":"1.0","id":1,"method":"hello","params":{}}
    );

    const unknown = try expectMalformed(error.UnknownCommand,
        \\{"jsonrpc":"2.0","id":3,"method":"tree.destroy","params":{}}
    );

    try testing.expectEqual(@as(i64, 3), unknown.id.?.integer);
}

test "parameters with an unknown member or a malformed id are refused" {
    _ = try expectMalformed(error.InvalidParams, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"chat.read\",\"params\":{\"chat\":\"" ++
        chat_text ++ "\",\"limit\":5,\"limt\":5}}");

    _ = try expectMalformed(error.InvalidParams,
        \\{"jsonrpc":"2.0","id":1,"method":"chat.read","params":{"chat":"not-an-id","limit":5}}
    );
}

test "a reply is a response with a result" {
    var buffer: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);

    try encodeReply(&writer, .{ .string = "a" }, .{ .@"node.append" = .{ .node = try .fromText(node_text) } });

    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":\"a\",\"result\":{\"node\":\"" ++ node_text ++ "\"}}",
        writer.buffered(),
    );
}

test "a failure is a response with an error" {
    var buffer: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);

    try encodeFailure(&writer, .{ .integer = 2 }, .{ .code = .conflict, .head = try .fromText(node_text) });

    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32003,\"message\":\"conflict\"," ++
            "\"data\":{\"code\":\"conflict\",\"head\":\"" ++ node_text ++ "\"}}}",
        writer.buffered(),
    );

    writer = .fixed(&buffer);

    try encodeFailure(&writer, null, refusal(error.ParseError));

    try testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"parse_error","data":{"code":"parse_error"}}}
    , writer.buffered());
}

test "an event is a notification" {
    var buffer: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);

    try encodeEvent(&writer, .{
        .tree = try .fromText(chat_text),
        .seq = 4,
        .body = .{ .@"chat.moved" = .{ .chat = try .fromText(chat_text), .head = try .fromText(node_text) } },
    });

    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"method\":\"chat.moved\",\"params\":{\"tree\":\"" ++ chat_text ++
            "\",\"seq\":4,\"data\":{\"chat\":\"" ++ chat_text ++ "\",\"head\":\"" ++ node_text ++ "\"}}}",
        writer.buffered(),
    );
}

test "decoding arbitrary bytes does not crash" {
    try testing.fuzz({}, fuzzDecode, .{});
}

fn fuzzDecode(context: void, smith: *testing.Smith) !void {
    _ = context;

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var line: [512]u8 = undefined;
    var diagnostics: Diagnostics = .{};

    const len = smith.slice(&line);

    _ = decode(arena.allocator(), line[0..len], &diagnostics) catch return;
}
