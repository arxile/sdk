// SPDX-License-Identifier: MPL-2.0

//! The extensions that ship with the SDK. Each is a pure transform that
//! handles effects of one kind and performs no input or output.

const std = @import("std");
const effects = @import("effects");

const extensions = @This();

/// The wire formats that ship, by the names a host chooses among. Each is
/// the name of its file below.
pub const Dialect = enum {
    scripted,
    anthropic,
    chat_completions,
    generate_content,
    responses,

    pub fn format(dialect: Dialect) effects.format.Format {
        return switch (dialect) {
            inline else => |name| @field(extensions, @tagName(name)).format,
        };
    }
};

// A file of a format that is public below has its name above, and the format
// has it as well.
comptime {
    for (std.enums.values(Dialect)) |dialect| {
        if (!std.mem.eql(u8, dialect.format().name, @tagName(dialect))) {
            @compileError("the format in `" ++ @tagName(dialect) ++ "` calls itself `" ++ dialect.format().name ++ "`");
        }
    }

    for (@typeInfo(extensions).@"struct".decl_names) |name| {
        const declared = @field(extensions, name);

        if (@TypeOf(declared) != type or @typeInfo(declared) != .@"struct" or !@hasDecl(declared, "format")) continue;

        if (@TypeOf(declared.format) == effects.format.Format and !@hasField(Dialect, name)) {
            @compileError("`" ++ name ++ "` is a wire format, and `Dialect` does not name it");
        }
    }
}

pub const anthropic = @import("format/anthropic.zig");
pub const chat_completions = @import("format/openai/chat_completions.zig");
pub const generate_content = @import("format/google/generate_content.zig");
pub const responses = @import("format/openai/responses.zig");
pub const scripted = @import("format/scripted.zig");

pub const answer = @import("answer.zig");
pub const fault = @import("fault.zig");
pub const sse = @import("sse.zig");
pub const transcript = @import("transcript.zig");

const testing = std.testing;

test {
    testing.refAllDecls(@This());
}

test "every format of a provider asks for the rest of a reply cut short, or names it for an endpoint that goes on in it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const sample = transcript.sample;
    const request = sample.asked(sample.bo, &.{sample.began(sample.bo, "Good mor")});

    // The first is the scripted one, which adds no words.
    for (std.enums.values(Dialect)[1..]) |dialect| {
        errdefer std.debug.print("format {t}\n", .{dialect});

        const closed = try dialect.format().encode(arena.allocator(), .{ .model = "m" }, request);
        const open = try dialect.format().encode(arena.allocator(), .{ .model = "m", .quirks = .{ .prefill = true } }, request);

        try testing.expect(std.mem.find(u8, closed.body, transcript.continuing) != null);
        try testing.expectEqual(null, closed.resumes);
        try testing.expect(std.mem.find(u8, open.body, transcript.continuing) == null);
        try testing.expectEqual(sample.some_node, open.resumes);
    }
}
