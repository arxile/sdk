// SPDX-License-Identifier: MPL-2.0

//! Runs a command, passes on what it writes, and ends it when it takes too
//! long. The build gives a test a limit and a run none, so a command that
//! hangs would hold the build for good.

const std = @import("std");

/// What a test is given as well, which `docs.zig` compares.
pub const limit: std.Io.Duration = .fromSeconds(60);

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    if (args.len < 2) return error.ExpectedCommand;

    var child = try std.process.spawn(io, .{ .argv = args[1..], .stdout = .pipe });
    defer child.kill(io);

    var streams: std.Io.File.MultiReader.Buffer(1) = undefined;
    var output: std.Io.File.MultiReader = undefined;

    output.init(init.gpa, io, streams.toStreams(), &.{child.stdout.?});
    defer output.deinit();

    const timeout: std.Io.Timeout = .{ .duration = .{ .raw = limit, .clock = .awake } };

    // The output ends with the command.
    output.fillRemaining(timeout.toDeadline(io)) catch |err| switch (err) {
        error.Timeout => {
            child.kill(io);

            std.process.fatal("{s} ran for longer than {f} and was ended", .{ args[1], limit });
        },
        else => |failure| return failure,
    };

    try output.checkAnyError();
    try std.Io.File.stdout().writeStreamingAll(io, output.reader(0).buffered());

    const term = try child.wait(io);

    if (!term.success()) std.process.fatal("{s} {f}", .{ args[1], term });
}
