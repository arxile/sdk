// SPDX-License-Identifier: MIT

//! Identifiers. Each kind of thing has an id type of its own, so that the id
//! of a node cannot stand where the id of a chat is expected. On the wire an
//! id is the canonical text of a UUID.

const std = @import("std");

pub const Kind = enum { tree, chat, node, participant, generation };

pub const ParseError = error{InvalidId};

pub fn Id(comptime id_kind: Kind) type {
    return struct {
        bytes: [16]u8,

        const Self = @This();

        pub const kind = id_kind;

        /// The length of the canonical text: 32 digits and four hyphens.
        pub const text_len = 36;

        /// The offsets of the hyphens in the canonical text.
        const hyphens = [_]usize{ 8, 13, 18, 23 };

        pub fn eql(a: Self, b: Self) bool {
            return std.mem.eql(u8, &a.bytes, &b.bytes);
        }

        pub fn toText(id: Self) [text_len]u8 {
            const digits = "0123456789abcdef";

            var text: [text_len]u8 = undefined;
            var at: usize = 0;

            for (id.bytes) |byte| {
                if (std.mem.findScalar(usize, &hyphens, at) != null) {
                    text[at] = '-';
                    at += 1;
                }

                text[at] = digits[byte >> 4];
                text[at + 1] = digits[byte & 0x0f];
                at += 2;
            }

            return text;
        }

        pub fn fromText(text: []const u8) ParseError!Self {
            if (text.len != text_len) return error.InvalidId;

            var id: Self = undefined;
            var at: usize = 0;

            for (&id.bytes) |*byte| {
                if (std.mem.findScalar(usize, &hyphens, at) != null) {
                    if (text[at] != '-') return error.InvalidId;

                    at += 1;
                }

                const high = std.fmt.charToDigit(text[at], 16) catch return error.InvalidId;
                const low = std.fmt.charToDigit(text[at + 1], 16) catch return error.InvalidId;

                byte.* = high << 4 | low;
                at += 2;
            }

            return id;
        }

        pub fn jsonStringify(id: Self, jw: *std.json.Stringify) std.json.Stringify.Error!void {
            const text = id.toText();

            try jw.write(@as([]const u8, &text));
        }

        /// Without this, a parse from text would take the id as a struct
        /// of bytes and refuse its canonical form.
        pub fn jsonParse(
            allocator: std.mem.Allocator,
            source: anytype,
            options: std.json.ParseOptions,
        ) std.json.ParseError(@TypeOf(source.*))!Self {
            _ = options;

            return switch (try source.nextAlloc(allocator, .alloc_if_needed)) {
                .string, .allocated_string => |text| fromText(text) catch error.UnexpectedToken,
                else => error.UnexpectedToken,
            };
        }

        pub fn jsonParseFromValue(
            allocator: std.mem.Allocator,
            source: std.json.Value,
            options: std.json.ParseOptions,
        ) std.json.ParseFromValueError!Self {
            _ = allocator;
            _ = options;

            return switch (source) {
                .string => |text| fromText(text) catch error.UnexpectedToken,
                else => error.UnexpectedToken,
            };
        }
    };
}

pub const TreeId = Id(.tree);
pub const ChatId = Id(.chat);
pub const NodeId = Id(.node);
pub const ParticipantId = Id(.participant);
pub const GenerationId = Id(.generation);

test "an id survives its text form" {
    const id: NodeId = .{ .bytes = .{
        0x01, 0x93, 0xa5, 0xc0, 0x7e, 0x11, 0x7a, 0x2b,
        0x8f, 0x00, 0xde, 0xad, 0xbe, 0xef, 0x12, 0x34,
    } };

    const text = id.toText();

    try std.testing.expectEqualStrings("0193a5c0-7e11-7a2b-8f00-deadbeef1234", &text);
    try std.testing.expect(id.eql(try NodeId.fromText(&text)));
}

test "malformed text is not an id" {
    const malformed = [_][]const u8{
        "",
        "0193a5c0-7e11-7a2b-8f00-deadbeef123",
        "0193a5c0-7e11-7a2b-8f00-deadbeef12345",
        "0193a5c07e117a2b8f00deadbeef1234----",
        "0193a5c0_7e11-7a2b-8f00-deadbeef1234",
        "0193a5c0-7e11-7a2b-8f00-deadbeefzz34",
    };

    for (malformed) |text| {
        try std.testing.expectError(error.InvalidId, NodeId.fromText(text));
    }
}

test "ids of different kinds are different types" {
    try std.testing.expect(NodeId != ChatId);
}

test "an id parses from JSON text in its canonical form only" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const Holder = struct { node: NodeId };
    const canonical = "{\"node\":\"0193a5c0-7e11-7a2b-8f00-deadbeef1234\"}";
    const as_bytes = "{\"node\":{\"bytes\":[1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16]}}";

    const parsed = try std.json.parseFromSliceLeaky(Holder, arena.allocator(), canonical, .{});

    try std.testing.expectEqual(0x01, parsed.node.bytes[0]);

    try std.testing.expectError(
        error.UnexpectedToken,
        std.json.parseFromSliceLeaky(Holder, arena.allocator(), as_bytes, .{}),
    );
}
