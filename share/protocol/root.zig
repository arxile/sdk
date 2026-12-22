// SPDX-License-Identifier: MIT

//! The contract between a client and the core: the types of commands,
//! results, events, and errors. The schema of the protocol derives from them.

const std = @import("std");

/// The version of the protocol. Zero means that no version is promised yet.
pub const version: u32 = 0;

pub const command = @import("message/command.zig");
pub const definition = @import("definition.zig");
pub const event = @import("message/event.zig");
pub const failure = @import("message/failure.zig");
pub const id = @import("id.zig");
pub const model = @import("model.zig");
pub const notice = @import("message/notice.zig");
pub const wire = @import("wire.zig");

test {
    std.testing.refAllDecls(@This());
}
