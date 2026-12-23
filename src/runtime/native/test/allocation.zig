// SPDX-License-Identifier: MPL-2.0

//! What becomes of a command and of an answer that meet a failed allocation.

const std = @import("std");

const scenes = @import("scenes.zig");
const transport = @import("../port/transport/scripted.zig");

const Allocator = std.mem.Allocator;
const Bench = scenes.Bench;
const Client = scenes.Client;
const Scene = scenes.Scene;
const code = scenes.code;
const delta = scenes.delta;
const end = scenes.end;
const events = scenes.events;
const get = scenes.get;
const response = scenes.response;
const result = scenes.result;
const testing = std.testing;
const textOf = scenes.textOf;

test "a command that meets a failed allocation is refused, and the state is as it was" {
    var failing: testing.FailingAllocator = .init(testing.allocator, .{});

    var bench: Bench = .init(.{ .gpa = failing.allocator() });
    defer bench.deinit();

    var operator: Client = try .open(&bench, .operator);

    const before = bench.runtime.kernel.fingerprint();
    const create = .{ .participants = .{.{ .kind = "human", .name = "Ann" }}, .chat = "main" };

    // Every allocation from here on fails.
    failing.fail_index = failing.alloc_index;

    try testing.expectEqualStrings("failed", try code(try operator.call("tree.create", create)));
    try testing.expect(failing.has_induced_failure);
    try testing.expectEqual(before, bench.runtime.kernel.fingerprint());

    failing.fail_index = std.math.maxInt(usize);

    _ = try result(try operator.call("tree.create", create));
}

/// Fails `run` allocations in a row, the ones that come after `countdown`
/// others, and no other. A run of one is met by a second try; a run of two
/// defeats the second try as well.
const FailingRun = struct {
    child: Allocator,
    run: usize = 1,
    countdown: ?usize = null,
    failed: bool = false,

    fn allocator(faults: *FailingRun) Allocator {
        // Nothing grows in place, so that each growth is an allocation
        // that can fail.
        return .{ .ptr = faults, .vtable = &.{ .alloc = alloc, .resize = Allocator.noResize, .remap = Allocator.noRemap, .free = free } };
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const faults: *FailingRun = @ptrCast(@alignCast(context));

        if (faults.countdown) |left| {
            if (left == 0) {
                faults.failed = true;
                faults.run -= 1;

                if (faults.run == 0) faults.countdown = null;

                return null;
            }

            faults.countdown = left - 1;
        }

        return faults.child.rawAlloc(len, alignment, ret_addr);
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const faults: *FailingRun = @ptrCast(@alignCast(context));

        faults.child.rawFree(memory, alignment, ret_addr);
    }
};

/// How the answers of a sweep ended.
const Tally = struct {
    /// Taken whole although an allocation failed.
    survived: usize = 0,
    /// Ended as an internal failure.
    abandoned: usize = 0,
};

/// Streams one answer again and again, with `run` failed allocations placed
/// one allocation later each time, until the answer goes through without
/// meeting them.
fn sweepAnswer(run: usize) !Tally {
    const whole = "Good morning.";

    const script = [_]transport.Answer{&.{ delta(0, .open, "Good "), delta(0, .open, "morning."), end }};

    var tally: Tally = .{};
    var countdown: usize = 0;

    while (true) : (countdown += 1) {
        var faults: FailingRun = .{ .child = testing.allocator, .run = run };

        var bench: Bench = .init(.{ .gpa = faults.allocator(), .script = &script });
        defer bench.deinit();

        const arena = bench.arena.allocator();

        var operator: Client = try .open(&bench, .operator);

        const scene = try Scene.set(&operator);

        _ = try result(try scene.start(&operator, scene.root));

        faults.countdown = countdown;

        // Only an end that cannot be told stops the runtime layer.
        bench.runtime.pump() catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expect(faults.failed);

            continue;
        };

        const followed = try operator.lines();
        const added = try events(arena, followed, .@"node.added");
        const failed = try events(arena, followed, .@"generation.failed");

        try testing.expectEqual(0, bench.runtime.calls.count());
        try testing.expectEqual(0, bench.runtime.kernel.generations.count());

        if (failed.len == 1) {
            // The generation was given up, and what it had received stays.
            try testing.expect(faults.failed);
            try testing.expectEqualStrings("internal", (try get(failed[0], &.{"category"})).string);
            try testing.expectEqual(0, (try events(arena, followed, .@"generation.finished")).len);

            if (added.len == 1) {
                try testing.expect((try get(added[0], &.{ "node", "incomplete" })).bool);
                try testing.expectStringStartsWith(whole, try textOf(added[0]));
            }

            tally.abandoned += 1;

            continue;
        }

        // No delta was lost and none was taken twice.
        try testing.expectEqual(1, added.len);
        try testing.expectEqualStrings(whole, try textOf(added[0]));
        try testing.expectEqual(1, (try events(arena, followed, .@"generation.finished")).len);

        if (!faults.failed) return tally;

        tally.survived += 1;
    }
}

test "an answer that meets a failed allocation is taken whole or ends as an internal failure" {
    // One failure falls in a step of the kernel, which is tried again.
    try testing.expect((try sweepAnswer(1)).survived != 0);

    // Two in a row defeat the second try, and the generation is given up.
    try testing.expect((try sweepAnswer(2)).abandoned != 0);
}

test "a generation whose call cannot begin ends as an internal failure" {
    const script = [_]transport.Answer{&.{.hold}};

    var stillborn: usize = 0;
    var countdown: usize = 0;

    // The failure is placed one allocation later each time, until the
    // command goes through without meeting it.
    while (true) : (countdown += 1) {
        var faults: FailingRun = .{ .child = testing.allocator };

        var bench: Bench = .init(.{ .gpa = faults.allocator(), .script = &script });
        defer bench.deinit();

        const arena = bench.arena.allocator();

        var operator: Client = try .open(&bench, .operator);

        const scene = try Scene.set(&operator);

        faults.countdown = countdown;

        const followed = try scene.start(&operator, scene.root);

        faults.countdown = null;

        // The failure fell before or in the step: the command is refused.
        if ((try response(followed)).object.get("error") != null) {
            try testing.expectEqualStrings("failed", try code(followed));
            try testing.expectEqual(0, bench.runtime.kernel.generations.count());

            continue;
        }

        const failed = try events(arena, followed, .@"generation.failed");

        if (failed.len == 1) {
            // The generation began in the kernel, and its call did not.
            try testing.expectEqualStrings("internal", (try get(failed[0], &.{"category"})).string);
            try testing.expectEqual(0, bench.runtime.calls.count());
            try testing.expectEqual(0, bench.runtime.kernel.generations.count());

            // The chat is free again.
            _ = try result(try operator.call("chat.move", .{ .chat = scene.chat, .expect = scene.root, .to = scene.root }));

            stillborn += 1;

            continue;
        }

        try testing.expectEqual(1, bench.runtime.calls.count());

        if (!faults.failed) break;
    }

    try testing.expect(stillborn != 0);
}
