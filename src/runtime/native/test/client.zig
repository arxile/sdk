// SPDX-License-Identifier: MPL-2.0

//! What a client sends and hears: messages that are none, streams that end
//! or take no more, and the course of a generation as each may see it.

const std = @import("std");

const scenes = @import("scenes.zig");
const serve = @import("../serve.zig").serve;
const transport = @import("../port/transport/scripted.zig");

const Bench = scenes.Bench;
const Client = scenes.Client;
const Scene = scenes.Scene;
const Value = std.json.Value;
const code = scenes.code;
const delta = scenes.delta;
const events = scenes.events;
const get = scenes.get;
const idOf = scenes.idOf;
const testing = std.testing;

test "a streamed generation reaches each client as it may see it" {
    // The second chunk begins in the middle of an item. The provider says
    // what it took before its text, as Anthropic does, and once more after.
    const script = [_]transport.Answer{&.{
        .{ .chunk = "{\"input\":17}\n{\"delta\":{\"part\":0,\"hidden\":true,\"text\":\"She is early.\"}}\n{\"delta\":{\"part\":1,\"hid" },
        .{ .chunk = "den\":false,\"text\":\"Good morning.\"}}\n{\"input\":99}\n{\"finished\":{}}\n" },
    }};

    var bench: Bench = .init(.{ .script = &script });
    defer bench.deinit();

    const arena = bench.arena.allocator();

    var operator: Client = try .open(&bench, .operator);

    const scene = try Scene.set(&operator);

    var ann: Client = try .open(&bench, .{ .participant = try .fromText(scene.ann) });

    const said = try scene.greet(&ann, "Hello.");

    _ = try operator.lines();

    _, const seen = try scene.generate(&operator, try idOf(said));
    const projected = try ann.lines();

    // The operator sees the thought and the speech.
    const deltas = try events(arena, seen, .@"generation.delta");
    const added = try events(arena, seen, .@"node.added");
    const finished = try events(arena, seen, .@"generation.finished");

    try testing.expectEqual(2, deltas.len);
    try testing.expectEqual(0, (try get(deltas[0], &.{"part"})).integer);
    try testing.expectEqualStrings("She is early.", (try get(deltas[0], &.{"text"})).string);
    try testing.expectEqual(1, (try get(deltas[1], &.{"part"})).integer);
    try testing.expectEqualStrings("Good morning.", (try get(deltas[1], &.{"text"})).string);
    try testing.expectEqual(1, added.len);
    try testing.expectEqual(2, (try get(added[0], &.{ "node", "parts" })).array.items.len);
    try testing.expect(!(try get(added[0], &.{ "node", "incomplete" })).bool);

    // The call outlived the report of its input, and the first report
    // counts. "Hello." is two tokens to the scripted format.
    try testing.expectEqual(2, (try get(added[0], &.{ "node", "provenance", "input", "estimate" })).integer);
    try testing.expectEqual(17, (try get(added[0], &.{ "node", "provenance", "input", "reported" })).integer);
    try testing.expectEqual(1, (try events(arena, seen, .@"chat.moved")).len);
    try testing.expectEqual(1, finished.len);

    try testing.expectEqualStrings(try idOf(added[0]), (try get(finished[0], &.{"node"})).string);

    // Ann sees the speech alone, numbered as she will find it in the node.
    const open_deltas = try events(arena, projected, .@"generation.delta");
    const open_added = try events(arena, projected, .@"node.added");

    try testing.expectEqual(1, open_deltas.len);
    try testing.expectEqual(0, (try get(open_deltas[0], &.{"part"})).integer);
    try testing.expectEqualStrings("Good morning.", (try get(open_deltas[0], &.{"text"})).string);
    try testing.expectEqual(1, open_added.len);
    try testing.expectEqual(1, (try get(open_added[0], &.{ "node", "parts" })).array.items.len);
    try testing.expectEqual(1, (try events(arena, projected, .@"generation.finished")).len);

    // The call carried the path as Bo sees it.
    const body = bench.runtime.ports.transport.scripted.bodies.items[0];

    try testing.expect(std.mem.find(u8, body, "Hello.") != null);
    try testing.expect(std.mem.find(u8, body, scene.bo) != null);

    // The storage holds every change, numbered without a gap.
    var stored = std.mem.tokenizeScalar(u8, bench.runtime.ports.storage.memory.logs.values()[0].items, '\n');
    var seq: i64 = 0;

    // The first line names the format.
    _ = stored.next();

    while (stored.next()) |line| {
        const records = try std.json.parseFromSliceLeaky(Value, arena, line, .{});

        for (records.array.items) |record| {
            seq += 1;

            try testing.expectEqual(seq, (try get(record, &.{"seq"})).integer);
        }
    }

    // The tree, the chat, the binding, and twice a node and the move of the
    // head to it.
    try testing.expectEqual(7, seq);
}

test "a generation that cannot go on fails by the kind of its fault" {
    const script = [_]transport.Answer{
        &.{.{ .chunk = "not an item\n" }},
        &.{delta(0, .open, "So ")},
        &.{.{ .fail = .rate_limited }},
    };

    // The last call finds no answer in the script.
    const expected = [_]struct { category: []const u8, keeps: bool }{
        .{ .category = "invalid_response", .keeps = false },
        .{ .category = "invalid_response", .keeps = true },
        .{ .category = "rate_limited", .keeps = false },
        .{ .category = "unavailable", .keeps = false },
    };

    var bench: Bench = .init(.{ .script = &script });
    defer bench.deinit();

    const arena = bench.arena.allocator();

    var operator: Client = try .open(&bench, .operator);

    const scene = try Scene.set(&operator);

    var head = scene.root;

    for (expected) |fault| {
        _, const followed = try scene.generate(&operator, head);
        const failed = try events(arena, followed, .@"generation.failed");
        const kept = try events(arena, followed, .@"node.added");

        try testing.expectEqual(1, failed.len);
        try testing.expectEqualStrings(fault.category, (try get(failed[0], &.{"category"})).string);
        try testing.expectEqual(@intFromBool(fault.keeps), kept.len);

        if (fault.keeps) head = try idOf(kept[0]);

        try testing.expectEqual(0, bench.runtime.calls.count());
    }
}

test "what is not a message is refused and changes nothing" {
    const line_len = 96;

    var bench: Bench = .init(.{ .options = .{ .line_len = line_len, .limits = .{ .definition_len = 64 } } });
    defer bench.deinit();

    var operator: Client = try .open(&bench, .operator);

    const before = bench.runtime.kernel.fingerprint();
    const overlong: [line_len + 1]u8 = @splat(' ');

    const refused = [_]struct { line: []const u8, code: []const u8 }{
        .{ .line = "not JSON", .code = "parse_error" },
        .{ .line = "[1,2,3]", .code = "invalid_request" },
        .{ .line = "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tree.destroy\"}", .code = "unknown_command" },
        .{ .line = "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"tree.read\"}", .code = "invalid_params" },
        .{ .line = &overlong, .code = "invalid_request" },
    };

    for (refused) |case| {
        try bench.runtime.receive(operator.connection, case.line);

        const answered = try operator.lines();

        try testing.expectEqual(1, answered.len);
        try testing.expectEqualStrings(case.code, try code(answered));
    }

    try testing.expectEqual(before, bench.runtime.kernel.fingerprint());
}

test "a stream is served a line to a message, and a line too long is passed over" {
    const overlong: [200]u8 = @splat('x');

    const input = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"hello\",\"params\":{\"versions\":[0]}}\r\n" ++
        overlong ++ "\n" ++
        " \r\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tree.read\",\"params\":{\"tree\":\"0193a5c0-7e11-7a2b-8f00-000000000000\"}}";

    var bench: Bench = .init(.{});
    defer bench.deinit();

    // The stream arrives in pieces that end anywhere.
    var buffer: [128]u8 = undefined;
    var reader: testing.Reader = .init(&buffer, &.{ .{ .buffer = input[0..100] }, .{ .buffer = input[100..] } });
    var written: std.Io.Writer.Allocating = .init(bench.arena.allocator());

    try serve(&bench.runtime, .operator, &reader.interface, &written.writer);

    var lines = std.mem.tokenizeScalar(u8, written.writer.buffered(), '\n');

    try testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":1,"result":{"version":0,"role":{"operator":{}}}}
    , lines.next().?);

    try testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"invalid_request","data":{"code":"invalid_request"}}}
    , lines.next().?);

    try testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":2,"error":{"code":-32002,"message":"not_found","data":{"code":"not_found"}}}
    , lines.next().?);

    try testing.expectEqual(null, lines.next());

    // The connection closed with the stream.
    try testing.expectEqual(0, bench.runtime.sinks.count());
    try testing.expectEqual(0, bench.runtime.kernel.connections.count());
}

test "a stream whose client takes no more is served no longer" {
    var bench: Bench = .init(.{});
    defer bench.deinit();

    var reader: std.Io.Reader = .fixed(
        \\{"jsonrpc":"2.0","id":1,"method":"hello","params":{"versions":[0]}}
        \\{"jsonrpc":"2.0","id":2,"method":"hello","params":{"versions":[0]}}
        \\
    );

    var deaf: std.Io.Writer = .failing;

    try testing.expectError(error.WriteFailed, serve(&bench.runtime, .operator, &reader, &deaf));
    try testing.expectEqual(0, bench.runtime.sinks.count());
    try testing.expectEqual(0, bench.runtime.kernel.connections.count());
}

test "a client that takes no more is closed, and the others go on" {
    var bench: Bench = .init(.{});
    defer bench.deinit();

    var operator: Client = try .open(&bench, .operator);
    var deaf: std.Io.Writer = .failing;

    const gone = try bench.runtime.open(.operator, &deaf);

    try testing.expect(bench.runtime.connected(gone));

    try bench.runtime.receive(gone, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"hello\",\"params\":{\"versions\":[0]}}");

    try testing.expect(!bench.runtime.connected(gone));
    try testing.expectEqual(1, bench.runtime.kernel.connections.count());

    _ = try Scene.set(&operator);
}

test "the text before an answer that runs on without an item is kept" {
    const runaway: [64]u8 = @splat('x');

    // The stream goes on, so it is not its end that ends the answer.
    const script = [_]transport.Answer{&.{
        .{ .chunk = "{\"delta\":{\"part\":0,\"hidden\":false,\"text\":\"Hi\"}}\n" ++ runaway },
        .hold,
    }};

    var bench: Bench = .init(.{ .options = .{ .pending_len = 32, .limits = .{ .generated_len = 16 } }, .script = &script });
    defer bench.deinit();

    const arena = bench.arena.allocator();

    var operator: Client = try .open(&bench, .operator);

    const scene = try Scene.set(&operator);

    _, const followed = try scene.generate(&operator, scene.root);
    const failed = try events(arena, followed, .@"generation.failed");
    const kept = try events(arena, followed, .@"node.added");

    try testing.expectEqual(1, failed.len);
    try testing.expectEqualStrings("invalid_response", (try get(failed[0], &.{"category"})).string);
    try testing.expectEqual(1, kept.len);
    try testing.expect((try get(kept[0], &.{ "node", "incomplete" })).bool);
    try testing.expectEqual(0, bench.runtime.calls.count());
}
