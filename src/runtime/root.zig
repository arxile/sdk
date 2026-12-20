// SPDX-License-Identifier: MPL-2.0

//! The runtime layer: it drives the kernel and executes the effects the
//! kernel requests. All input and output of the SDK happens here.

const std = @import("std");

pub const native = @import("native/root.zig");

test {
    std.testing.refAllDecls(@This());
}
