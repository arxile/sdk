// SPDX-License-Identifier: MPL-2.0

//! The clock: where the kernel's time comes from.

const std = @import("std");

pub const Clock = union(enum) {
    /// The wall clock of the system.
    system: std.Io,
    /// Starts at the given time and moves one millisecond at every reading,
    /// so that a run repeats.
    stepping: i64,

    /// Milliseconds since the Unix epoch.
    pub fn now(clock: *Clock) i64 {
        switch (clock.*) {
            .system => |io| return std.Io.Clock.real.now(io).toMilliseconds(),
            .stepping => |*at| {
                defer at.* +|= 1;

                return at.*;
            },
        }
    }
};

test "a stepping clock moves one millisecond at every reading" {
    var clock: Clock = .{ .stepping = 1_700_000_000_000 };

    try std.testing.expectEqual(1_700_000_000_000, clock.now());
    try std.testing.expectEqual(1_700_000_000_001, clock.now());
}
