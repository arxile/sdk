// SPDX-License-Identifier: MPL-2.0

//! A transport that calls nobody. It answers each call from a script, so
//! that a run needs no network and repeats.

const std = @import("std");
const effects = @import("effects");
const protocol = @import("protocol");

const inbox_zig = @import("../inbox.zig");

const Allocator = std.mem.Allocator;
const Category = effects.Category;
const GenerationId = protocol.id.GenerationId;

/// What a call has come to. The bytes it names are the script's.
pub const Event = inbox_zig.Call;

/// One move of a scripted answer.
pub const Step = union(enum) {
    /// Bytes of the answer.
    chunk: []const u8,
    /// The answer stalls until the transport is released again.
    hold,
    /// The call fails, as a call that lost its provider would.
    fail: Category,
    /// The provider answers with no success.
    refuse: Event.Refused,
};

/// The answer to one call. When its steps run out, the answer has ended.
pub const Answer = []const Step;

pub const ParseError = error{InvalidScript} || Allocator.Error;

/// How deep a script may nest. What it sends is written anew, and the writer
/// of the standard library has room for so many levels.
const max_depth: usize = 256;

/// Reads a script: a JSON array of answers, each an array of steps. A step
/// is `{"send": value}`, which sends the value as one line of JSON, or
/// `{"text": string}`, which sends the string as it is, or `{"hold":{}}`,
/// or `{"fail": category}`, or `{"refuse": {"status": number, "body":
/// string}}`. The result lives in `arena`.
pub fn parse(arena: Allocator, text: []const u8) ParseError![]const Answer {
    const Written = union(enum) {
        send: std.json.Value,
        text: []const u8,
        hold,
        fail: Category,
        refuse: Event.Refused,
    };

    const shallow = protocol.wire.nestsWithin(arena, text, max_depth) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidScript,
    };

    if (!shallow) return error.InvalidScript;

    const written = std.json.parseFromSliceLeaky([]const []const Written, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidScript,
    };

    const answers = try arena.alloc(Answer, written.len);

    for (written, answers) |source, *answer| {
        const steps = try arena.alloc(Step, source.len);

        for (source, steps) |step, *parsed| {
            parsed.* = switch (step) {
                .send => |value| .{ .chunk = try line(arena, value) },
                .text => |bytes| .{ .chunk = bytes },
                .hold => .hold,
                .fail => |category| .{ .fail = category },
                .refuse => |refused| .{ .refuse = refused },
            };
        }

        answer.* = steps;
    }

    return answers;
}

fn line(arena: Allocator, value: std.json.Value) Allocator.Error![]const u8 {
    return arena.print("{f}\n", .{std.json.fmt(value, .{})});
}

pub const Scripted = struct {
    gpa: Allocator,
    /// The answers, in the order the calls are made. A call past the last
    /// of them fails as unavailable.
    script: []const Answer,
    /// The body of each call the script answered, in that order.
    bodies: std.ArrayList([]const u8) = .empty,
    /// The calls in progress, in the order they began.
    running: std.array_hash_map.Auto(GenerationId, Cursor) = .empty,

    const Cursor = struct {
        answer: Answer,
        /// The step that comes next.
        at: usize = 0,
        /// Set once the answer was found standing at a hold. Only then
        /// does a release move it on, so that a hold always stalls the
        /// answer, the one it begins with included.
        held: bool = false,
    };

    /// `script` outlives the transport.
    pub fn init(gpa: Allocator, script: []const Answer) Scripted {
        return .{ .gpa = gpa, .script = script };
    }

    pub fn deinit(transport: *Scripted) void {
        for (transport.bodies.items) |body| transport.gpa.free(body);

        transport.bodies.deinit(transport.gpa);
        transport.running.deinit(transport.gpa);
    }

    /// Begins a call. `generation` names it in the events that follow.
    pub fn start(transport: *Scripted, generation: GenerationId, body: []const u8) Allocator.Error!void {
        const answered = transport.bodies.items.len;

        try transport.running.ensureUnusedCapacity(transport.gpa, 1);

        if (answered == transport.script.len) {
            transport.running.putAssumeCapacity(generation, .{ .answer = &.{.{ .fail = .unavailable }} });

            return;
        }

        try transport.bodies.ensureUnusedCapacity(transport.gpa, 1);

        const kept = try transport.gpa.dupe(u8, body);

        transport.bodies.appendAssumeCapacity(kept);
        transport.running.putAssumeCapacity(generation, .{ .answer = transport.script[answered] });
    }

    /// Ends a call without an event. A call that has ended is passed over.
    pub fn cancel(transport: *Scripted, generation: GenerationId) void {
        _ = transport.running.orderedRemove(generation);
    }

    /// Lets every answer that was found standing at a hold move past it.
    pub fn release(transport: *Scripted) void {
        for (transport.running.values()) |*cursor| {
            if (!cursor.held) continue;

            cursor.at += 1;
            cursor.held = false;
        }
    }

    /// The next event of the calls in progress, or null when every one of
    /// them stands at a hold.
    pub fn next(transport: *Scripted) ?Event {
        for (transport.running.keys(), transport.running.values()) |generation, *cursor| {
            if (cursor.at == cursor.answer.len) return transport.end(generation, .ended);

            switch (cursor.answer[cursor.at]) {
                .chunk => |bytes| {
                    cursor.at += 1;

                    return .{ .generation = generation, .what = .{ .chunk = bytes } };
                },
                .hold => cursor.held = true,
                .fail => |category| return transport.end(generation, .{ .failed = category }),
                .refuse => |refused| return transport.end(generation, .{ .refused = refused }),
            }
        }

        return null;
    }

    fn end(transport: *Scripted, generation: GenerationId, what: Event.What) Event {
        _ = transport.running.orderedRemove(generation);

        return .{ .generation = generation, .what = what };
    }
};

const testing = std.testing;

const first: GenerationId = .{ .bytes = @splat(1) };
const second: GenerationId = .{ .bytes = @splat(2) };

test "a script is read into the answers it describes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const script = try parse(arena.allocator(),
        \\[
        \\  [{"send": {"delta": {"part": 0, "hidden": false, "text": "Hi."}}}, {"hold": {}}, {"send": {"finished": {}}}],
        \\  [{"fail": "rate_limited"}],
        \\  [{"text": "data: {}\n\n"}, {"refuse": {"status": 429, "body": "Slow down."}}]
        \\]
    );

    try testing.expectEqual(3, script.len);
    try testing.expectEqualStrings("data: {}\n\n", script[2][0].chunk);
    try testing.expectEqual(429, script[2][1].refuse.status);
    try testing.expectEqualStrings("Slow down.", script[2][1].refuse.body);
    try testing.expectEqualStrings("{\"delta\":{\"part\":0,\"hidden\":false,\"text\":\"Hi.\"}}\n", script[0][0].chunk);
    try testing.expectEqual(.hold, script[0][1]);
    try testing.expectEqualStrings("{\"finished\":{}}\n", script[0][2].chunk);
    try testing.expectEqual(.rate_limited, script[1][0].fail);
}

test "what is not a script is refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const invalid = [_][]const u8{
        "",
        "{}",
        "[{\"hold\":{}}]",
        "[[{\"wait\":{}}]]",
        "[[{\"fail\":\"tired\"}]]",
    };

    for (invalid) |text| {
        try testing.expectError(error.InvalidScript, parse(arena.allocator(), text));
    }
}

test "a script nests as deep as what it sends can be written, and no deeper" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    // The script, the answer, and the step lie around what is sent.
    const open: [max_depth - 3]u8 = @splat('[');
    const close: [max_depth - 3]u8 = @splat(']');

    const script = try parse(arena.allocator(), "[[{\"send\":" ++ open ++ close ++ "}]]");

    try testing.expectEqualStrings(open ++ close ++ "\n", script[0][0].chunk);
    try testing.expectError(error.InvalidScript, parse(arena.allocator(), "[[{\"send\":[" ++ open ++ close ++ "]}]]"));
}

test "an answer runs to its hold, and past it once released" {
    var transport: Scripted = .init(testing.allocator, &.{&.{ .{ .chunk = "a" }, .hold, .{ .chunk = "b" } }});
    defer transport.deinit();

    try transport.start(first, "body");

    try testing.expectEqualStrings("a", transport.next().?.what.chunk);
    try testing.expectEqual(null, transport.next());

    transport.release();

    try testing.expectEqualStrings("b", transport.next().?.what.chunk);
    try testing.expectEqual(.ended, transport.next().?.what);
    try testing.expectEqual(null, transport.next());
    try testing.expectEqualStrings("body", transport.bodies.items[0]);
}

test "a hold stalls the answer it begins" {
    var transport: Scripted = .init(testing.allocator, &.{&.{ .hold, .{ .chunk = "a" } }});
    defer transport.deinit();

    try transport.start(first, "");

    // The answer was not yet found at its hold, so there is none to release.
    transport.release();

    try testing.expectEqual(null, transport.next());

    transport.release();

    try testing.expectEqualStrings("a", transport.next().?.what.chunk);
}

test "a call is refused where the script says" {
    var transport: Scripted = .init(testing.allocator, &.{&.{
        .{ .refuse = .{ .status = 401, .body = "No." } },
        .{ .chunk = "never" },
    }});
    defer transport.deinit();

    try transport.start(first, "");

    const refused = transport.next().?.what.refused;

    try testing.expectEqual(401, refused.status);
    try testing.expectEqualStrings("No.", refused.body);
    try testing.expectEqual(null, transport.next());
}

test "a call fails where the script says, and when the script has no answer left" {
    var transport: Scripted = .init(testing.allocator, &.{&.{.{ .fail = .rate_limited }}});
    defer transport.deinit();

    try transport.start(first, "");
    try transport.start(second, "");

    const scripted = transport.next().?;
    const unanswered = transport.next().?;

    try testing.expectEqual(first, scripted.generation);
    try testing.expectEqual(.rate_limited, scripted.what.failed);
    try testing.expectEqual(second, unanswered.generation);
    try testing.expectEqual(.unavailable, unanswered.what.failed);
    try testing.expectEqual(1, transport.bodies.items.len);
}

test "a canceled call tells nothing more" {
    var transport: Scripted = .init(testing.allocator, &.{&.{ .{ .chunk = "a" }, .{ .chunk = "b" } }});
    defer transport.deinit();

    try transport.start(first, "");

    try testing.expectEqualStrings("a", transport.next().?.what.chunk);

    transport.cancel(first);
    transport.cancel(first);

    try testing.expectEqual(null, transport.next());
}
