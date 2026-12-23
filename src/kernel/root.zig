// SPDX-License-Identifier: MPL-2.0

//! The kernel: a deterministic automaton that takes commands and the results
//! of effects and yields results, events, and requests for effects. It
//! performs no input or output.

const std = @import("std");

const kernel = @import("kernel.zig");

pub const Answer = kernel.Answer;
pub const Change = kernel.Change;
pub const ConnectionId = kernel.ConnectionId;
pub const Delivery = kernel.Delivery;
pub const Input = kernel.Input;
pub const Kernel = kernel.Kernel;
pub const Limits = kernel.Limits;
pub const Output = kernel.Output;

pub const Macro = @import("context/macro.zig").Macro;
pub const Restore = @import("state/restore.zig").Restore;
pub const durable = @import("step.zig").durable;
pub const entropy_len = @import("ids.zig").entropy_len;

test {
    std.testing.refAllDecls(@This());

    _ = @import("context/macro.zig");
    _ = @import("context/names.zig");
    _ = @import("context/prompt.zig");
    _ = @import("context/window.zig");
    _ = @import("ids.zig");
    _ = @import("state/tree.zig");
    _ = @import("test/allocation.zig");
    _ = @import("test/handle/binding.zig");
    _ = @import("test/handle/definition.zig");
    _ = @import("test/handle/generation.zig");
    _ = @import("test/handle/request.zig");
    _ = @import("test/handle/session.zig");
    _ = @import("test/restoring.zig");
}
