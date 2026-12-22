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

pub const anthropic = @import("format/anthropic.zig");
pub const chat_completions = @import("format/openai/chat_completions.zig");
pub const generate_content = @import("format/google/generate_content.zig");
pub const responses = @import("format/openai/responses.zig");
pub const scripted = @import("format/scripted.zig");

pub const answer = @import("answer.zig");
pub const fault = @import("fault.zig");
pub const sse = @import("sse.zig");
pub const transcript = @import("transcript.zig");

test {
    std.testing.refAllDecls(@This());
}
