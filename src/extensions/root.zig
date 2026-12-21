// SPDX-License-Identifier: MPL-2.0

//! The extensions that ship with the SDK. Each is a pure transform that
//! handles effects of one kind and performs no input or output.

const std = @import("std");

/// The wire formats.
pub const format = struct {
    pub const scripted = @import("format/scripted.zig");
};

pub const sse = @import("sse.zig");

test {
    std.testing.refAllDecls(@This());
}
