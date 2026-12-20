// SPDX-License-Identifier: MPL-2.0

//! The command-line client: the protocol as lines of JSON over standard
//! input and output. It serves one client, as an operator, until the input
//! ends.

const std = @import("std");
const native = @import("runtime").native;

const usage =
    \\usage: arxile [--script <file>] [--time <milliseconds>] [--seed <number>]
    \\
    \\Speaks the protocol as lines of JSON: commands on standard input,
    \\responses and events on standard output.
    \\
    \\  --script <file>        answer each generation from the script in <file>
    \\  --time <milliseconds>  start the clock at this time since the Unix epoch
    \\                         and move it one millisecond at every step
    \\  --seed <number>        derive every id from this number
    \\
    \\A run with --time and --seed repeats byte for byte.
    \\
;

/// The bytes of memory the changes of a session may take.
const storage_len = 1 << 30;

/// The bytes of a script. The file is the user's own; the bound only keeps
/// a wrong path from filling the memory.
const script_len = 64 << 20;

const Flag = enum { @"--script", @"--time", @"--seed" };

const Arguments = struct {
    script: ?[]const u8 = null,
    time: ?i64 = null,
    seed: ?u64 = null,

    fn parse(args: []const [:0]const u8) error{Invalid}!Arguments {
        var arguments: Arguments = .{};
        var at: usize = 0;

        while (at < args.len) : (at += 2) {
            const flag = std.meta.stringToEnum(Flag, args[at]) orelse return error.Invalid;

            if (at + 1 == args.len) return error.Invalid;

            const value = args[at + 1];

            switch (flag) {
                .@"--script" => arguments.script = value,
                .@"--time" => arguments.time = std.fmt.parseInt(i64, value, 10) catch return error.Invalid,
                .@"--seed" => arguments.seed = std.fmt.parseInt(u64, value, 10) catch return error.Invalid,
            }
        }

        return arguments;
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    const arguments = Arguments.parse(args[1..]) catch {
        try std.Io.File.stderr().writeStreamingAll(init.io, usage);

        std.process.exit(2);
    };

    const script: []const native.transport.Answer = if (arguments.script) |path| script: {
        const text = std.Io.Dir.cwd().readFileAlloc(init.io, path, arena, .limited(script_len)) catch |err|
            std.process.fatal("cannot read the script {s}: {t}", .{ path, err });

        break :script native.transport.parse(arena, text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidScript => std.process.fatal("{s} is not a script", .{path}),
        };
    } else &.{};

    var runtime: native.Runtime = .init(init.gpa, .{}, .{
        .clock = if (arguments.time) |start| .{ .stepping = start } else .{ .system = init.io },
        .entropy = if (arguments.seed) |seed| .{ .seeded = .init(seed) } else .{ .system = init.io },
        .storage = .init(init.gpa, storage_len),
        .transport = .init(init.gpa, script),
    });
    defer runtime.deinit();

    const line = try arena.alloc(u8, runtime.options.line_len + native.line_end_len);

    var out: [4096]u8 = undefined;
    var stdin = std.Io.File.stdin().readerStreaming(init.io, line);
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &out);

    // The process is local to its user, who may see and do everything.
    try native.serve(&runtime, .operator, &stdin.interface, &stdout.interface);
}

const testing = std.testing;

test "the arguments are flags, each with its value" {
    const arguments = try Arguments.parse(&.{ "--seed", "7", "--script", "answers.json", "--time", "1700000000000" });

    try testing.expectEqualStrings("answers.json", arguments.script.?);
    try testing.expectEqual(1_700_000_000_000, arguments.time.?);
    try testing.expectEqual(7, arguments.seed.?);
    try testing.expectEqual(Arguments{}, try Arguments.parse(&.{}));
}

test "an unknown flag, a missing value, and a value that is no number are refused" {
    const invalid = [_][]const [:0]const u8{
        &.{"--help"},
        &.{"--script"},
        &.{ "--seed", "seven" },
        &.{ "--time", "1e3" },
        &.{ "--seed", "-1" },
    };

    for (invalid) |args| {
        try testing.expectError(error.Invalid, Arguments.parse(args));
    }
}
