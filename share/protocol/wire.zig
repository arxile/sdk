// SPDX-License-Identifier: MIT

//! The framing of the protocol: JSON-RPC 2.0. A command is a request, its
//! reply or its failure is a response, and an event is a notification. One
//! message is one JSON value.

const std = @import("std");

const command = @import("message/command.zig");
const event = @import("message/event.zig");
const failure = @import("message/failure.zig");
const notice = @import("message/notice.zig");

const Command = command.Command;
const Event = event.Event;
const Failure = failure.Failure;
const Notice = notice.Notice;
const Reply = command.Reply;

pub const jsonrpc: []const u8 = "2.0";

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

/// How deep the values of a request may nest.
pub const max_depth: usize = 16;

comptime {
    @setEvalBranchQuota(10_000);

    const commands = @typeInfo(Command).@"union";

    for (commands.field_names, commands.field_types) |name, Params| {
        // The parameters lie in a request.
        const deepest = 1 + depth(Params);

        if (deepest > max_depth) {
            @compileError(std.fmt.comptimePrint("a request of `{s}` nests {d} levels deep, and `max_depth` lets {d} in", .{ name, deepest, max_depth }));
        }
    }
}

/// How deep a `T` nests at most when it is written.
fn depth(comptime T: type) usize {
    if (std.meta.hasFn(T, "jsonStringify")) return 0;

    return switch (@typeInfo(T)) {
        .optional => |info| depth(info.child),
        .pointer => |info| if (info.child == u8) 0 else 1 + depth(info.child),
        .void => 1,
        inline .@"struct", .@"union" => |info| {
            var most: usize = 0;

            for (info.field_types) |Field| most = @max(most, depth(Field));

            return 1 + most;
        },
        else => 0,
    };
}

/// Decodes one request. The result lives in `arena` and keeps no pointer
/// into `line`. A request is taken only in the form the protocol writes:
/// an unknown member, a member given twice, and a value of another JSON
/// type than its field are refused, so that no client comes to rely on a
/// form that a later version could not keep.
pub fn decode(arena: std.mem.Allocator, line: []const u8, diagnostics: *Diagnostics) DecodeError!Request {
    const shallow = nestsWithin(arena, line, max_depth) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.ParseError,
    };

    if (!shallow) return error.InvalidRequest;

    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // The text is JSON, and what it says is not a request.
        error.DuplicateField => return error.InvalidRequest,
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

            if (!canonical(Params, params)) return error.InvalidParams;

            const parsed = std.json.parseFromValueLeaky(Params, arena, params, .{}) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidParams,
            };

            return .{ .id = request_id, .command = @unionInit(Command, @tagName(tag), parsed) };
        },
    }
}

/// Whether the values of a JSON text nest no deeper than `most`. The parser
/// of the standard library has no bound for the depth and keeps a stack for
/// all of it, so that a short line of brackets takes hundreds of times its
/// size in memory, and its writer panics at a value that is deeper than it
/// has room for. This reads the text once and keeps nothing of it.
pub fn nestsWithin(arena: std.mem.Allocator, text: []const u8, most: usize) std.json.Scanner.NextError!bool {
    var scanner: std.json.Scanner = .initCompleteInput(arena, text);
    defer scanner.deinit();

    while (true) {
        const token = try scanner.next();

        if (scanner.stackHeight() > most) return false;
        if (token == .end_of_document) return true;
    }
}

/// Whether `value` has the form the protocol writes for `T`. The parser of
/// the standard library takes more: an integer from a string or from a
/// whole float, an enum from its index, and a string from an array of
/// numbers. Members that are missing or unknown are left to that parser.
fn canonical(comptime T: type, value: std.json.Value) bool {
    // Such a type reads its own form and refuses any other.
    if (std.meta.hasFn(T, "jsonParseFromValue")) return true;

    switch (@typeInfo(T)) {
        .bool => return value == .bool,
        // The parser keeps an integer past the signed 64 bits as its digits,
        // which a field without a sign may still hold.
        .int => return value == .integer or value == .number_string,
        .@"enum" => return value == .string,
        .void => return value == .object and value.object.count() == 0,
        .optional => |info| return value == .null or canonical(info.child, value),
        .pointer => |info| {
            if (info.size != .slice) @compileError("the protocol has no form for " ++ @typeName(T));
            if (info.child == u8) return value == .string;
            if (value != .array) return false;

            for (value.array.items) |item| {
                if (!canonical(info.child, item)) return false;
            }

            return true;
        },
        .@"struct" => |info| {
            if (value != .object) return false;

            inline for (info.field_names, info.field_types) |name, Field| {
                if (value.object.get(name)) |member| {
                    if (!canonical(Field, member)) return false;
                }
            }

            return true;
        },
        .@"union" => |info| {
            if (value != .object or value.object.count() != 1) return false;

            inline for (info.field_names, info.field_types) |name, Field| {
                if (value.object.get(name)) |member| return canonical(Field, member);
            }

            return false;
        },
        else => @compileError("the protocol has no form for " ++ @typeName(T)),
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
    switch (reply) {
        inline else => |payload| try std.json.Stringify.value(.{
            .jsonrpc = jsonrpc,
            .id = request_id,
            .result = payload,
        }, .{}, writer),
    }
}

/// `request_id` is null when the request was too malformed to have one.
pub fn encodeFailure(writer: *std.Io.Writer, request_id: ?RequestId, refused: Failure) std.Io.Writer.Error!void {
    // The data of an error names only what applies to its code.
    var jw: std.json.Stringify = .{ .writer = writer, .options = .{ .emit_null_optional_fields = false } };

    // Member by member, because the id is written when it is null too.
    try jw.beginObject();
    try jw.objectField("jsonrpc");
    try jw.write(jsonrpc);
    try jw.objectField("id");
    try jw.write(request_id);
    try jw.objectField("error");
    try jw.write(.{ .code = @backingInt(refused.code), .message = @tagName(refused.code), .data = refused });
    try jw.endObject();
}

pub fn encodeEvent(writer: *std.Io.Writer, occurred: Event) std.Io.Writer.Error!void {
    switch (occurred.body) {
        inline else => |payload, tag| try std.json.Stringify.value(.{
            .jsonrpc = jsonrpc,
            .method = @tagName(tag),
            .params = .{ .tree = occurred.tree, .seq = occurred.seq, .data = payload },
        }, .{}, writer),
    }
}

/// A notice has the form of an event without what a tree gives one.
pub fn encodeNotice(writer: *std.Io.Writer, given: Notice) std.Io.Writer.Error!void {
    switch (given) {
        inline else => |payload, tag| try std.json.Stringify.value(.{
            .jsonrpc = jsonrpc,
            .method = @tagName(tag),
            .params = .{ .data = payload },
        }, .{}, writer),
    }
}

/// The bytes that a value of the protocol takes when it is written. A
/// member that is unset is written as well, so a short request may hold a
/// long value.
pub fn lengthOf(value: anytype) u64 {
    return std.fmt.count("{f}", .{std.json.fmt(value, .{})});
}

const id = @import("id.zig");
const testing = std.testing;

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

    try testing.expectEqual(7, request.id.integer);
    try testing.expectEqual(try id.ChatId.fromText(chat_text), append.chat);
    try testing.expectEqual(try id.NodeId.fromText(node_text), append.expect);
    try testing.expectEqual(2, append.parts.len);
    try testing.expectEqual(author, append.parts[0].visibility.only[0]);
    try testing.expectEqualStrings("a thought", append.parts[0].content.text);
    try testing.expectEqual(.all, append.parts[1].visibility);
}

test "the deepest request of the protocol is within the bound" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const line =
        \\{"jsonrpc":"2.0","id":1,"method":"definition.put","params":{"name":"Bo","body":{"card":{"description":"Tall.",
        \\"lorebook":{"entries":[{"content":"Rain.","keys":[{"plain":"rain"}],"filters":[{"said":"none","keys":[
        \\{"pattern":{"text":"sn.w","flags":"i"}}]}],"place":{"before":{}}}]}}}}}
    ;

    var diagnostics: Diagnostics = .{};

    const request = try decode(arena.allocator(), line, &diagnostics);
    const card = request.command.@"definition.put".body.card;
    const entry = card.lorebook.?.entries[0];

    // What the request left out is unset, or as the type has it.
    try testing.expectEqual(null, card.personality);
    try testing.expectEqual(null, entry.id);
    try testing.expect(entry.enabled);
    try testing.expectEqual(.before, entry.place.?);
    try testing.expectEqualStrings("sn.w", entry.filters[0].keys[0].pattern.text);
}

test "a request may omit parameters only where none is required" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var diagnostics: Diagnostics = .{};

    const request = try decode(arena.allocator(),
        \\{"jsonrpc":"2.0","id":1,"method":"tree.list"}
    , &diagnostics);

    try testing.expect(request.command == .@"tree.list");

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

    try testing.expectEqual(3, unknown.id.?.integer);
}

test "parameters with an unknown member or a malformed id are refused" {
    _ = try expectMalformed(error.InvalidParams, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"chat.read\",\"params\":{\"chat\":\"" ++
        chat_text ++ "\",\"limit\":5,\"limt\":5}}");

    _ = try expectMalformed(error.InvalidParams,
        \\{"jsonrpc":"2.0","id":1,"method":"chat.read","params":{"chat":"not-an-id","limit":5}}
    );
}

test "a value of another JSON type than its field is refused" {
    const read = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"chat.read\",\"params\":{\"chat\":\"" ++ chat_text ++ "\",\"limit\":";

    // The integer written as a string and as a float.
    _ = try expectMalformed(error.InvalidParams, read ++ "\"5\"}}");
    _ = try expectMalformed(error.InvalidParams, read ++ "5.0}}");

    const create = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tree.create\",\"params\":{\"chat\":\"main\",\"participants\":";

    // The enum written as its index, and the string as an array of bytes.
    _ = try expectMalformed(error.InvalidParams, create ++ "[{\"kind\":1,\"name\":\"Ann\"}]}}");
    _ = try expectMalformed(error.InvalidParams, create ++ "[{\"kind\":\"human\",\"name\":[65,110,110]}]}}");

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var diagnostics: Diagnostics = .{};

    const request = try decode(arena.allocator(), create ++ "[{\"kind\":\"human\",\"name\":\"Ann\"}]}}", &diagnostics);

    try testing.expectEqualStrings("Ann", request.command.@"tree.create".participants[0].name);
}

test "an integer is taken over the whole range of its field, and no further" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const put = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"definition.put\",\"params\":{\"name\":\"a\",\"body\":{\"parameters\":{\"seed\":";
    const close = "}}}}";

    var diagnostics: Diagnostics = .{};

    inline for (.{ 0, std.math.maxInt(i64), std.math.maxInt(i64) + 1, std.math.maxInt(u64) }) |seed_value| {
        const request = try decode(arena.allocator(), std.fmt.comptimePrint("{s}{d}{s}", .{ put, seed_value, close }), &diagnostics);

        try testing.expectEqual(seed_value, request.command.@"definition.put".body.parameters.seed.?);
    }

    for ([_][]const u8{ "18446744073709551616", "-1", "1e19", "1e999", "1e99999", "9223372036854775808.0" }) |digits| {
        _ = try expectMalformed(error.InvalidParams, try std.mem.concat(arena.allocator(), u8, &.{ put, digits, close }));
    }
}

test "a request that nests too deep or names a member twice is not a request" {
    const open: [max_depth + 1]u8 = @splat('[');
    const close: [max_depth + 1]u8 = @splat(']');
    const deep = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"hello\",\"params\":{\"versions\":" ++ open ++ close ++ "}}";

    _ = try expectMalformed(error.InvalidRequest, deep);

    _ = try expectMalformed(error.InvalidRequest,
        \\{"jsonrpc":"2.0","id":1,"id":2,"method":"hello","params":{"versions":[0]}}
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

test "the length of a value is that of its text" {
    const content: @import("model.zig").Content = .{ .text = "a\n" };

    try testing.expectEqual("{\"text\":\"a\\n\"}".len, lengthOf(content));
}

test "a notice is a notification without a tree and a number" {
    var line: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&line);

    try encodeNotice(&writer, .{ .@"definition.deleted" = .{ .definition = try .fromText(chat_text), .version = null } });

    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"method\":\"definition.deleted\",\"params\":{\"data\":{\"definition\":\"" ++ chat_text ++ "\",\"version\":null}}}",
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
    // Random bytes seldom pass for JSON, so the search starts from requests.
    try testing.fuzz({}, fuzzDecode, .{ .corpus = &.{
        check.seed("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"hello\",\"params\":{\"versions\":[0]}}"),
        check.seed("{\"jsonrpc\":\"2.0\",\"id\":\"a\",\"method\":\"chat.read\",\"params\":{\"chat\":\"" ++ chat_text ++ "\",\"limit\":5}}"),
        check.seed("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"node.append\",\"params\":{\"chat\":\"" ++ chat_text ++
            "\",\"expect\":\"" ++ node_text ++ "\",\"author\":\"" ++ author_text ++
            "\",\"parts\":[{\"visibility\":{\"only\":[\"" ++ author_text ++ "\"]},\"content\":{\"text\":\"a\"}}]}}"),
    } });
}

fn fuzzDecode(_: void, smith: *testing.Smith) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var line: [512]u8 = undefined;
    var diagnostics: Diagnostics = .{};

    const len = smith.slice(&line);

    _ = decode(arena.allocator(), line[0..len], &diagnostics) catch return;
}

/// What the fuzz tests of every module share. Outside a test it is nothing.
pub const check = if (@import("builtin").is_test) struct {
    /// An input for a test that takes a slice: the length, then the bytes.
    pub fn seed(comptime bytes: []const u8) []const u8 {
        const len = comptime std.mem.toBytes(std.mem.nativeToLittle(u32, bytes.len));

        return comptime len ++ bytes;
    }
} else struct {};
