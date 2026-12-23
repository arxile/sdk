// SPDX-License-Identifier: MPL-2.0

//! The clock: where the kernel's time comes from, and how far the local
//! time is ahead of it.

const std = @import("std");

pub const Zone = @import("clock/zone.zig").Zone;

pub const Clock = union(enum) {
    /// The wall clock of the system.
    system: System,
    /// Starts at the given time and moves one millisecond at every reading,
    /// so that a run repeats. Its local time is UTC, wherever it runs.
    stepping: i64,

    pub const System = struct {
        io: std.Io,
        zone: Zone,
    };

    pub const Reading = struct {
        /// Milliseconds since the Unix epoch.
        time: i64,
        /// The minutes that the local time is ahead of UTC.
        offset: i32,
    };

    pub fn read(clock: *Clock) Reading {
        switch (clock.*) {
            .system => |system| {
                const time = std.Io.Clock.real.now(system.io).toMilliseconds();

                return .{ .time = time, .offset = system.zone.offset(time) };
            },
            .stepping => |*at| {
                defer at.* +|= 1;

                return .{ .time = at.*, .offset = 0 };
            },
        }
    }
};

test "a stepping clock moves one millisecond at every reading, and is told in UTC" {
    var clock: Clock = .{ .stepping = 1_700_000_000_000 };

    try std.testing.expectEqual(Clock.Reading{ .time = 1_700_000_000_000, .offset = 0 }, clock.read());
    try std.testing.expectEqual(Clock.Reading{ .time = 1_700_000_000_001, .offset = 0 }, clock.read());
}

test {
    _ = Zone;
}
