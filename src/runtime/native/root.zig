// SPDX-License-Identifier: MPL-2.0

//! The runtime layer for a native host, and the ports it reaches the
//! outside through.

const std = @import("std");
const effects = @import("effects");
const extensions = @import("extensions");

const runtime = @import("runtime.zig");

pub const Dialect = extensions.Dialect;
pub const Error = runtime.Error;
pub const Key = effects.format.Call.Key;
pub const Options = runtime.Options;
pub const Ports = runtime.Ports;
pub const Provider = runtime.Provider;
pub const Quirk = effects.format.Quirk;
pub const Runtime = runtime.Runtime;
pub const Target = effects.format.Target;

pub const ServeError = @import("serve.zig").Error;
pub const line_end_len = @import("serve.zig").line_end_len;
pub const serve = @import("serve.zig").serve;

pub const Clock = @import("port/clock.zig").Clock;
pub const Entropy = @import("port/entropy.zig").Entropy;
pub const Zone = @import("port/clock.zig").Zone;
pub const inbox = @import("port/inbox.zig");
pub const storage = @import("port/storage.zig");
pub const transport = @import("port/transport.zig");

test {
    std.testing.refAllDecls(@This());

    _ = @import("test/allocation.zig");
    _ = @import("test/client.zig");
    _ = @import("test/provider.zig");
    _ = @import("test/storage.zig");
}
