// SPDX-License-Identifier: MPL-2.0

//! The runtime layer driven as a host drives it, with a clock, an entropy,
//! and a transport that the test fixes. A client here is a connection whose
//! lines the test writes and reads as JSON.

const std = @import("std");
const protocol = @import("protocol");
const kernel_zig = @import("kernel");

const runtime_zig = @import("runtime.zig");
const serve = @import("serve.zig").serve;
const transport = @import("port/transport.zig");

const testing = std.testing;
const Allocator = std.mem.Allocator;
const Runtime = runtime_zig.Runtime;
const Value = std.json.Value;

/// The form of a variant without a payload.
const Empty = struct {};

/// A budget that no test here fills.
const roomy: protocol.model.Budget = .{ .window = 1 << 20, .reserve = 1 << 10 };

const Bench = struct {
    /// Holds the lines the test writes and the lines it reads.
    arena: std.heap.ArenaAllocator,
    runtime: Runtime,

    fn init(gpa: Allocator, script: []const transport.Answer) Bench {
        return .initWith(gpa, .{}, 1 << 20, script);
    }

    fn initWith(gpa: Allocator, options: runtime_zig.Options, storage_len: usize, script: []const transport.Answer) Bench {
        return .{
            .arena = .init(testing.allocator),
            .runtime = .init(gpa, options, .{
                .clock = .{ .stepping = 1_700_000_000_000 },
                .entropy = .{ .seeded = .init(1) },
                .storage = .init(gpa, storage_len),
                .transport = .init(gpa, script),
            }),
        };
    }

    fn deinit(bench: *Bench) void {
        bench.runtime.deinit();
        bench.arena.deinit();
    }
};

const Client = struct {
    bench: *Bench,
    connection: kernel_zig.ConnectionId,
    /// Everything the runtime layer wrote to the client.
    written: *std.Io.Writer.Allocating,
    /// How much of it the test has read.
    read: usize = 0,
    /// The id of the last request.
    sent: i64 = 0,

    fn open(bench: *Bench, role: protocol.model.Role) !Client {
        const arena = bench.arena.allocator();
        const written = try arena.create(std.Io.Writer.Allocating);

        written.* = .init(arena);

        var client: Client = .{
            .bench = bench,
            .connection = try bench.runtime.open(role, &written.writer),
            .written = written,
        };

        _ = try result(try client.call("hello", .{ .versions = .{protocol.version} }));

        return client;
    }

    fn send(client: *Client, method: []const u8, params: anytype) !void {
        client.sent += 1;

        const line = try std.json.Stringify.valueAlloc(client.bench.arena.allocator(), .{
            .jsonrpc = "2.0",
            .id = client.sent,
            .method = method,
            .params = params,
        }, .{});

        try client.bench.runtime.receive(client.connection, line);
    }

    /// Sends a command and returns the lines it brought: its events, then
    /// its response, then what its effects brought right away.
    fn call(client: *Client, method: []const u8, params: anytype) ![]const Value {
        try client.send(method, params);

        return client.lines();
    }

    /// The lines that arrived since the last reading.
    fn lines(client: *Client) ![]const Value {
        const arena = client.bench.arena.allocator();
        const text = client.written.writer.buffered()[client.read..];

        client.read += text.len;

        // The runtime layer writes whole lines only.
        if (text.len != 0) try testing.expectEqual('\n', text[text.len - 1]);

        var parsed: std.ArrayList(Value) = .empty;
        var rest = std.mem.tokenizeScalar(u8, text, '\n');

        while (rest.next()) |line| {
            const value = try std.json.parseFromSliceLeaky(Value, arena, line, .{ .allocate = .alloc_always });

            try parsed.append(arena, value);
        }

        return parsed.items;
    }
};

/// A tree with a human, Ann, and a character, Bo, made by an operator.
const Scene = struct {
    root: []const u8,
    chat: []const u8,
    ann: []const u8,
    bo: []const u8,

    fn set(operator: *Client) !Scene {
        const created = try result(try operator.call("tree.create", .{
            .participants = .{
                .{ .kind = "human", .name = "Ann" },
                .{ .kind = "character", .name = "Bo" },
            },
            .chat = "main",
        }));

        const participants = (try get(created, &.{"participants"})).array.items;

        return .{
            .root = (try get(created, &.{"root"})).string,
            .chat = (try get(created, &.{"chat"})).string,
            .ann = participants[0].string,
            .bo = participants[1].string,
        };
    }

    /// Starts a generation as Bo at `head` and carries it forward.
    /// Returns its id and the lines that followed its start.
    fn generate(scene: Scene, operator: *Client, head: []const u8) !struct { []const u8, []const Value } {
        const started = try result(try operator.call("generation.start", .{
            .chat = scene.chat,
            .expect = head,
            .as = scene.bo,
            .budget = roomy,
        }));

        try operator.bench.runtime.pump();

        return .{ (try get(started, &.{"generation"})).string, try operator.lines() };
    }
};

fn delta(comptime part: u32, comptime hidden: bool, comptime text: []const u8) transport.Step {
    return .{ .chunk = std.fmt.comptimePrint(
        "{{\"delta\":{{\"part\":{d},\"hidden\":{},\"text\":\"{s}\"}}}}\n",
        .{ part, hidden, text },
    ) };
}

/// The member of `value` at the end of `path`.
fn get(value: Value, path: []const []const u8) !Value {
    var at = value;

    for (path) |name| {
        if (at != .object) return error.TestExpectedEqual;

        at = at.object.get(name) orelse return error.TestExpectedEqual;
    }

    return at;
}

/// The response among `lines`: the one line that carries the id of a request.
fn response(lines: []const Value) !Value {
    for (lines) |line| {
        if (line.object.get("id") != null) return line;
    }

    return error.TestExpectedEqual;
}

/// The result of the response among `lines`.
fn result(lines: []const Value) !Value {
    return get(try response(lines), &.{"result"});
}

/// The code of the failure among `lines`.
fn code(lines: []const Value) ![]const u8 {
    return (try get(try response(lines), &.{ "error", "data", "code" })).string;
}

/// The data of each event of one name among `lines`, in their order.
fn events(arena: Allocator, lines: []const Value, name: []const u8) ![]const Value {
    var found: std.ArrayList(Value) = .empty;

    for (lines) |line| {
        const method = line.object.get("method") orelse continue;

        if (std.mem.eql(u8, method.string, name)) try found.append(arena, try get(line, &.{ "params", "data" }));
    }

    return found.items;
}

fn say(text: []const u8) struct { visibility: struct { all: Empty }, content: struct { text: []const u8 } } {
    return .{ .visibility = .{ .all = .{} }, .content = .{ .text = text } };
}

test "a streamed generation reaches each client as it may see it" {
    // The second chunk begins in the middle of an item. The provider says
    // what it took before its text, as Anthropic does, and once more after.
    const script = [_]transport.Answer{&.{
        .{ .chunk = "{\"input\":17}\n{\"delta\":{\"part\":0,\"hidden\":true,\"text\":\"She is early.\"}}\n{\"delta\":{\"part\":1,\"hid" },
        .{ .chunk = "den\":false,\"text\":\"Good morning.\"}}\n{\"input\":99}\n{\"finished\":{}}\n" },
    }};

    var bench: Bench = .init(testing.allocator, &script);
    defer bench.deinit();

    const arena = bench.arena.allocator();

    var operator: Client = try .open(&bench, .operator);

    const scene = try Scene.set(&operator);

    var ann: Client = try .open(&bench, .{ .participant = try .fromText(scene.ann) });

    const said = try result(try ann.call("node.append", .{
        .chat = scene.chat,
        .expect = scene.root,
        .author = scene.ann,
        .parts = .{say("Hello.")},
    }));

    _ = try operator.lines();

    _, const seen = try scene.generate(&operator, (try get(said, &.{"node"})).string);
    const projected = try ann.lines();

    // The operator sees the thought and the speech.
    const deltas = try events(arena, seen, "generation.delta");
    const added = try events(arena, seen, "node.added");
    const finished = try events(arena, seen, "generation.finished");

    try testing.expectEqual(@as(usize, 2), deltas.len);
    try testing.expectEqual(@as(i64, 0), (try get(deltas[0], &.{"part"})).integer);
    try testing.expectEqualStrings("She is early.", (try get(deltas[0], &.{"text"})).string);
    try testing.expectEqual(@as(i64, 1), (try get(deltas[1], &.{"part"})).integer);
    try testing.expectEqualStrings("Good morning.", (try get(deltas[1], &.{"text"})).string);
    try testing.expectEqual(@as(usize, 1), added.len);
    try testing.expectEqual(@as(usize, 2), (try get(added[0], &.{ "node", "parts" })).array.items.len);
    try testing.expect(!(try get(added[0], &.{ "node", "incomplete" })).bool);

    // The call outlived the report of its input, and the first report
    // counts. "Hello." is two tokens to the scripted format.
    try testing.expectEqual(@as(i64, 2), (try get(added[0], &.{ "node", "provenance", "input", "estimate" })).integer);
    try testing.expectEqual(@as(i64, 17), (try get(added[0], &.{ "node", "provenance", "input", "reported" })).integer);
    try testing.expectEqual(@as(usize, 1), (try events(arena, seen, "chat.moved")).len);
    try testing.expectEqual(@as(usize, 1), finished.len);

    try testing.expectEqualStrings(
        (try get(added[0], &.{ "node", "id" })).string,
        (try get(finished[0], &.{"node"})).string,
    );

    // Ann sees the speech alone, numbered as she will find it in the node.
    const open_deltas = try events(arena, projected, "generation.delta");
    const open_added = try events(arena, projected, "node.added");

    try testing.expectEqual(@as(usize, 1), open_deltas.len);
    try testing.expectEqual(@as(i64, 0), (try get(open_deltas[0], &.{"part"})).integer);
    try testing.expectEqualStrings("Good morning.", (try get(open_deltas[0], &.{"text"})).string);
    try testing.expectEqual(@as(usize, 1), open_added.len);
    try testing.expectEqual(@as(usize, 1), (try get(open_added[0], &.{ "node", "parts" })).array.items.len);
    try testing.expectEqual(@as(usize, 1), (try events(arena, projected, "generation.finished")).len);

    // The call carried the path as Bo sees it.
    const body = bench.runtime.ports.transport.bodies.items[0];

    try testing.expect(std.mem.find(u8, body, "Hello.") != null);
    try testing.expect(std.mem.find(u8, body, scene.bo) != null);

    // The storage holds every change, numbered without a gap.
    var stored = std.mem.tokenizeScalar(u8, bench.runtime.ports.storage.log.items, '\n');
    var seq: i64 = 0;

    while (stored.next()) |line| {
        const record = try std.json.parseFromSliceLeaky(Value, arena, line, .{});

        seq += 1;

        try testing.expectEqual(seq, (try get(record, &.{"seq"})).integer);
    }

    // The tree, the chat, and twice a node and the move of the head to it.
    try testing.expectEqual(@as(i64, 6), seq);
}

test "a canceled generation keeps the text it received and none when none arrived" {
    const script = [_]transport.Answer{
        &.{ delta(0, false, "And "), .hold, delta(0, false, "more") },
        &.{.hold},
    };

    var bench: Bench = .init(testing.allocator, &script);
    defer bench.deinit();

    const arena = bench.arena.allocator();

    var operator: Client = try .open(&bench, .operator);

    const scene = try Scene.set(&operator);
    const interrupted, const begun = try scene.generate(&operator, scene.root);

    try testing.expectEqual(@as(usize, 1), (try events(arena, begun, "generation.delta")).len);

    const stopped = try operator.call("generation.cancel", .{ .generation = interrupted });
    const kept = try events(arena, stopped, "node.added");
    const canceled = try events(arena, stopped, "generation.canceled");

    _ = try result(stopped);

    try testing.expectEqual(@as(usize, 1), kept.len);
    try testing.expect((try get(kept[0], &.{ "node", "incomplete" })).bool);
    try testing.expectEqual(@as(usize, 1), canceled.len);

    const head = (try get(kept[0], &.{ "node", "id" })).string;

    try testing.expectEqualStrings(head, (try get(canceled[0], &.{"node"})).string);

    // The rest of the answer never arrives.
    try bench.runtime.pump();

    try testing.expectEqual(@as(usize, 0), (try operator.lines()).len);

    const silent, const nothing = try scene.generate(&operator, head);

    try testing.expectEqual(@as(usize, 0), (try events(arena, nothing, "generation.delta")).len);

    const dropped = try operator.call("generation.cancel", .{ .generation = silent });
    const ended = try events(arena, dropped, "generation.canceled");

    try testing.expectEqual(@as(usize, 0), (try events(arena, dropped, "node.added")).len);
    try testing.expectEqual(@as(usize, 1), ended.len);
    try testing.expectEqual(.null, std.meta.activeTag(try get(ended[0], &.{"node"})));
    try testing.expectEqual(@as(usize, 0), bench.runtime.calls.count());
    try testing.expectEqual(@as(usize, 0), bench.runtime.ports.transport.running.count());
}

test "a generation that cannot go on fails by the kind of its fault" {
    const script = [_]transport.Answer{
        &.{.{ .chunk = "not an item\n" }},
        &.{delta(0, false, "So ")},
        &.{.{ .fail = .rate_limited }},
    };

    // The last call finds no answer in the script.
    const expected = [_]struct { category: []const u8, keeps: bool }{
        .{ .category = "invalid_response", .keeps = false },
        .{ .category = "invalid_response", .keeps = true },
        .{ .category = "rate_limited", .keeps = false },
        .{ .category = "unavailable", .keeps = false },
    };

    var bench: Bench = .init(testing.allocator, &script);
    defer bench.deinit();

    const arena = bench.arena.allocator();

    var operator: Client = try .open(&bench, .operator);

    const scene = try Scene.set(&operator);

    var head = scene.root;

    for (expected) |fault| {
        _, const followed = try scene.generate(&operator, head);
        const failed = try events(arena, followed, "generation.failed");
        const kept = try events(arena, followed, "node.added");

        try testing.expectEqual(@as(usize, 1), failed.len);
        try testing.expectEqualStrings(fault.category, (try get(failed[0], &.{"category"})).string);
        try testing.expectEqual(@intFromBool(fault.keeps), kept.len);

        if (fault.keeps) head = (try get(kept[0], &.{ "node", "id" })).string;

        try testing.expectEqual(@as(usize, 0), bench.runtime.calls.count());
    }
}

test "what is not a message is refused and changes nothing" {
    var bench: Bench = .initWith(testing.allocator, .{ .line_len = 96 }, 1 << 20, &.{});
    defer bench.deinit();

    var operator: Client = try .open(&bench, .operator);

    const before = bench.runtime.kernel.fingerprint();
    const overlong: [97]u8 = @splat(' ');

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

        try testing.expectEqual(@as(usize, 1), answered.len);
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

    var bench: Bench = .init(testing.allocator, &.{});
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
    try testing.expectEqual(@as(usize, 0), bench.runtime.sinks.count());
    try testing.expectEqual(@as(usize, 0), bench.runtime.kernel.connections.count());
}

test "a stream whose client takes no more is served no longer" {
    var bench: Bench = .init(testing.allocator, &.{});
    defer bench.deinit();

    var reader: std.Io.Reader = .fixed(
        \\{"jsonrpc":"2.0","id":1,"method":"hello","params":{"versions":[0]}}
        \\{"jsonrpc":"2.0","id":2,"method":"hello","params":{"versions":[0]}}
        \\
    );

    var deaf: std.Io.Writer = .failing;

    try testing.expectError(error.WriteFailed, serve(&bench.runtime, .operator, &reader, &deaf));
    try testing.expectEqual(@as(usize, 0), bench.runtime.sinks.count());
    try testing.expectEqual(@as(usize, 0), bench.runtime.kernel.connections.count());
}

test "the text before an answer that runs on without an item is kept" {
    const runaway: [64]u8 = @splat('x');

    const script = [_]transport.Answer{&.{
        .{ .chunk = "{\"delta\":{\"part\":0,\"hidden\":false,\"text\":\"Hi\"}}\n" ++ runaway },
    }};

    var bench: Bench = .initWith(testing.allocator, .{ .pending_len = 32 }, 1 << 20, &script);
    defer bench.deinit();

    const arena = bench.arena.allocator();

    var operator: Client = try .open(&bench, .operator);

    const scene = try Scene.set(&operator);

    _, const followed = try scene.generate(&operator, scene.root);
    const failed = try events(arena, followed, "generation.failed");
    const kept = try events(arena, followed, "node.added");

    try testing.expectEqual(@as(usize, 1), failed.len);
    try testing.expectEqualStrings("invalid_response", (try get(failed[0], &.{"category"})).string);
    try testing.expectEqual(@as(usize, 1), kept.len);
    try testing.expect((try get(kept[0], &.{ "node", "incomplete" })).bool);
    try testing.expectEqual(@as(usize, 0), bench.runtime.calls.count());
}

test "the storage takes a change before any client hears of it" {
    var bench: Bench = .initWith(testing.allocator, .{}, 16, &.{});
    defer bench.deinit();

    var operator: Client = try .open(&bench, .operator);

    const create = operator.send("tree.create", .{ .participants = .{.{ .kind = "human", .name = "Ann" }}, .chat = "main" });

    try testing.expectError(error.NoSpace, create);
    try testing.expectEqual(@as(usize, 0), (try operator.lines()).len);
}

test "a client that takes no more is closed, and the others go on" {
    var bench: Bench = .init(testing.allocator, &.{});
    defer bench.deinit();

    var operator: Client = try .open(&bench, .operator);
    var deaf: std.Io.Writer = .failing;

    const gone = try bench.runtime.open(.operator, &deaf);

    try testing.expect(bench.runtime.connected(gone));

    try bench.runtime.receive(gone, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"hello\",\"params\":{\"versions\":[0]}}");

    try testing.expect(!bench.runtime.connected(gone));
    try testing.expectEqual(@as(usize, 1), bench.runtime.kernel.connections.count());

    _ = try Scene.set(&operator);
}

test "a command that meets a failed allocation is refused, and the state is as it was" {
    var failing: testing.FailingAllocator = .init(testing.allocator, .{});

    var bench: Bench = .init(failing.allocator(), &.{});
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
        return .{ .ptr = faults, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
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

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const faults: *FailingRun = @ptrCast(@alignCast(context));

        return faults.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const faults: *FailingRun = @ptrCast(@alignCast(context));

        return faults.child.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const faults: *FailingRun = @ptrCast(@alignCast(context));

        faults.child.rawFree(memory, alignment, ret_addr);
    }
};

/// The text of the first part of the node that `added` tells of.
fn firstText(added: Value) ![]const u8 {
    const parts = (try get(added, &.{ "node", "parts" })).array.items;

    return (try get(parts[0], &.{ "content", "text" })).string;
}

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

    const script = [_]transport.Answer{&.{
        delta(0, false, "Good "),
        delta(0, false, "morning."),
        .{ .chunk = "{\"finished\":{}}\n" },
    }};

    var tally: Tally = .{};
    var countdown: usize = 0;

    while (true) : (countdown += 1) {
        var faults: FailingRun = .{ .child = testing.allocator, .run = run };

        var bench: Bench = .init(faults.allocator(), &script);
        defer bench.deinit();

        const arena = bench.arena.allocator();

        var operator: Client = try .open(&bench, .operator);

        const scene = try Scene.set(&operator);

        _ = try result(try operator.call("generation.start", .{
            .chat = scene.chat,
            .expect = scene.root,
            .as = scene.bo,
            .budget = roomy,
        }));

        faults.countdown = countdown;

        // Only the storage that does not take a change stops the runtime layer.
        bench.runtime.pump() catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expect(faults.failed);

            continue;
        };

        const followed = try operator.lines();
        const added = try events(arena, followed, "node.added");
        const failed = try events(arena, followed, "generation.failed");

        try testing.expectEqual(@as(usize, 0), bench.runtime.calls.count());
        try testing.expectEqual(@as(usize, 0), bench.runtime.kernel.generations.count());

        if (failed.len == 1) {
            // The generation was given up, and what it had received stays.
            try testing.expect(faults.failed);
            try testing.expectEqualStrings("internal", (try get(failed[0], &.{"category"})).string);
            try testing.expectEqual(@as(usize, 0), (try events(arena, followed, "generation.finished")).len);

            if (added.len == 1) {
                try testing.expect((try get(added[0], &.{ "node", "incomplete" })).bool);
                try testing.expectStringStartsWith(whole, try firstText(added[0]));
            }

            tally.abandoned += 1;

            continue;
        }

        // No delta was lost and none was taken twice.
        try testing.expectEqual(@as(usize, 1), added.len);
        try testing.expectEqualStrings(whole, try firstText(added[0]));
        try testing.expectEqual(@as(usize, 1), (try events(arena, followed, "generation.finished")).len);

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

        var bench: Bench = .init(faults.allocator(), &script);
        defer bench.deinit();

        const arena = bench.arena.allocator();

        var operator: Client = try .open(&bench, .operator);

        const scene = try Scene.set(&operator);

        faults.countdown = countdown;

        const followed = try operator.call("generation.start", .{
            .chat = scene.chat,
            .expect = scene.root,
            .as = scene.bo,
            .budget = roomy,
        });

        faults.countdown = null;

        // The failure fell before or in the step: the command is refused.
        if ((try response(followed)).object.get("error") != null) {
            try testing.expectEqualStrings("failed", try code(followed));
            try testing.expectEqual(@as(usize, 0), bench.runtime.kernel.generations.count());

            continue;
        }

        const failed = try events(arena, followed, "generation.failed");

        if (failed.len == 1) {
            // The generation began in the kernel, and its call did not.
            try testing.expectEqualStrings("internal", (try get(failed[0], &.{"category"})).string);
            try testing.expectEqual(@as(usize, 0), bench.runtime.calls.count());
            try testing.expectEqual(@as(usize, 0), bench.runtime.kernel.generations.count());

            // The chat is free again.
            _ = try result(try operator.call("chat.move", .{ .chat = scene.chat, .expect = scene.root, .to = scene.root }));

            stillborn += 1;

            continue;
        }

        try testing.expectEqual(@as(usize, 1), bench.runtime.calls.count());

        if (!faults.failed) break;
    }

    try testing.expect(stillborn != 0);
}
