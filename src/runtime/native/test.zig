// SPDX-License-Identifier: MPL-2.0

//! The runtime layer driven as a host drives it, with a clock, an entropy,
//! and a transport that the test fixes. A client here is a connection whose
//! lines the test writes and reads as JSON.

const std = @import("std");
const effects = @import("effects");
const extensions = @import("extensions");
const kernel_zig = @import("kernel");
const protocol = @import("protocol");

const Peer = @import("port/transport/peer.zig").Peer;
const Storage = @import("port/storage.zig").Storage;
const Transport = @import("port/transport.zig").Transport;
const runtime_zig = @import("runtime.zig");
const serve = @import("serve.zig").serve;
const transport = @import("port/transport/scripted.zig");

const Allocator = std.mem.Allocator;
const Runtime = runtime_zig.Runtime;
const Value = std.json.Value;
const testing = std.testing;

/// The form of a variant without a payload.
const Empty = struct {};

/// A budget that no test here fills.
const roomy: protocol.model.Budget = .{ .window = 1 << 20, .reserve = 1 << 10 };

/// The bytes of a storage that no test here fills.
const roomy_len: usize = 1 << 20;

/// Where the clock of a test starts, in milliseconds since the Unix epoch,
/// and the seed of its entropy. The ids in `asked` follow from the two.
const began: i64 = 1_700_000_000_000;
const seed: u64 = 1;

const Bench = struct {
    /// Holds the lines the test writes and the lines it reads.
    arena: std.heap.ArenaAllocator,
    runtime: Runtime,

    /// What a test sets otherwise than the rest.
    const Setup = struct {
        gpa: Allocator = testing.allocator,
        options: runtime_zig.Options = .{},
        /// Null for one in memory that no test here fills.
        storage: ?Storage = null,
        /// Null for one that answers from `script`.
        transport: ?Transport = null,
        script: []const transport.Answer = &.{},
        provider: runtime_zig.Provider = .{},
    };

    fn init(setup: Setup) Bench {
        return .{
            .arena = .init(testing.allocator),
            .runtime = .init(setup.gpa, testing.io, setup.options, .{
                .clock = .{ .stepping = began },
                .entropy = .{ .seeded = .init(seed) },
                .storage = setup.storage orelse .{ .memory = .init(setup.gpa, roomy_len) },
                .transport = setup.transport orelse .{ .scripted = .init(setup.gpa, setup.script) },
            }, setup.provider),
        };
    }

    fn deinit(bench: *Bench) void {
        bench.runtime.deinit();
        bench.arena.deinit();
    }

    /// Serves a client that sends `asked`, and returns the lines it is
    /// given until its generation has ended.
    fn serveAsked(bench: *Bench) ![]const u8 {
        var reader: std.Io.Reader = .fixed(asked);
        var written: std.Io.Writer.Allocating = .init(bench.arena.allocator());

        try serve(&bench.runtime, .operator, &reader, &written.writer);

        return written.writer.buffered();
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

/// A tree with a human, Ann, and a character, Bo, made by an operator, in
/// whose chat Bo is bound to the roomy budget.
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

        const scene: Scene = .{
            .root = (try get(created, &.{"root"})).string,
            .chat = (try get(created, &.{"chat"})).string,
            .ann = participants[0].string,
            .bo = participants[1].string,
        };

        _ = try result(try scene.bind(operator, scene.bo, null, .{ .character = .{ .budget = roomy } }));

        return scene;
    }

    /// Binds `participant`, whose binding the change `expect` set.
    fn bind(scene: Scene, operator: *Client, participant: []const u8, expect: ?i64, binding: anytype) ![]const Value {
        return operator.call("chat.bind", .{
            .chat = scene.chat,
            .participant = participant,
            .expect = expect,
            .binding = binding,
        });
    }

    /// Says `text` as Ann at the root, and returns what is kept of it.
    fn greet(scene: Scene, operator: *Client, text: []const u8) ![]const u8 {
        const lines = try operator.call("node.append", .{ .chat = scene.chat, .expect = scene.root, .author = scene.ann, .parts = .{say(text)} });
        const added = try events(operator.bench.arena.allocator(), lines, .@"node.added");
        const parts = (try get(added[0], &.{ "node", "parts" })).array.items;

        return (try get(parts[0], &.{ "content", "text" })).string;
    }

    /// Starts a generation as Bo at `head`.
    fn start(scene: Scene, operator: *Client, head: []const u8) ![]const Value {
        return operator.call("generation.start", .{ .chat = scene.chat, .expect = head, .as = scene.bo });
    }

    /// Starts a generation as Bo at `head` and carries it forward.
    /// Returns its id and the lines that followed its start.
    fn generate(scene: Scene, operator: *Client, head: []const u8) !struct { []const u8, []const Value } {
        const started = try result(try scene.start(operator, head));

        try operator.bench.runtime.pump();

        return .{ (try get(started, &.{"generation"})).string, try operator.lines() };
    }
};

/// A version of a definition, as a command names it.
const Reference = struct {
    definition: []const u8,
    version: []const u8,

    /// Puts a definition whose first version holds `body`.
    fn put(operator: *Client, body: anytype) !Reference {
        const made = try result(try operator.call("definition.put", .{ .name = "One", .body = body }));

        return .{ .definition = (try get(made, &.{"definition"})).string, .version = (try get(made, &.{"version"})).string };
    }
};

fn delta(comptime part: u32, comptime kind: enum { hidden, open }, comptime text: []const u8) transport.Step {
    return .{ .chunk = std.fmt.comptimePrint(
        "{{\"delta\":{{\"part\":{d},\"hidden\":{},\"text\":\"{s}\"}}}}\n",
        .{ part, kind == .hidden, text },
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
fn events(arena: Allocator, lines: []const Value, name: protocol.event.Name) ![]const Value {
    var found: std.ArrayList(Value) = .empty;

    for (lines) |line| {
        const method = line.object.get("method") orelse continue;

        if (std.mem.eql(u8, method.string, @tagName(name))) try found.append(arena, try get(line, &.{ "params", "data" }));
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

    var bench: Bench = .init(.{ .script = &script });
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

    try testing.expectEqualStrings(
        (try get(added[0], &.{ "node", "id" })).string,
        (try get(finished[0], &.{"node"})).string,
    );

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

        if (fault.keeps) head = (try get(kept[0], &.{ "node", "id" })).string;

        try testing.expectEqual(0, bench.runtime.calls.count());
    }
}

test "what is not a message is refused and changes nothing" {
    var bench: Bench = .init(.{ .options = .{ .line_len = 96, .limits = .{ .definition_len = 64 } } });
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

test "the text before an answer that runs on without an item is kept" {
    const runaway: [64]u8 = @splat('x');

    const script = [_]transport.Answer{&.{
        .{ .chunk = "{\"delta\":{\"part\":0,\"hidden\":false,\"text\":\"Hi\"}}\n" ++ runaway },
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

test "a change that the storage does not take is refused, and no client hears of it" {
    var bench: Bench = .init(.{ .storage = .{ .memory = .init(testing.allocator, 16) } });
    defer bench.deinit();

    const memory = &bench.runtime.ports.storage.memory;

    var operator: Client = try .open(&bench, .operator);

    const empty = bench.runtime.kernel.fingerprint();
    const refused = try operator.call("tree.create", .{ .participants = .{.{ .kind = "human", .name = "Ann" }}, .chat = "main" });

    try testing.expectEqual(1, refused.len);
    try testing.expectEqualStrings("failed", try code(refused));
    try testing.expectEqual(empty, bench.runtime.kernel.fingerprint());

    memory.capacity = roomy_len;

    const scene = try Scene.set(&operator);
    const before = bench.runtime.kernel.fingerprint();
    const append = .{ .chat = scene.chat, .expect = scene.root, .author = scene.ann, .parts = .{say("Hello.")} };

    memory.capacity = memory.size;

    const lost = try operator.call("node.append", append);

    try testing.expectEqual(1, lost.len);
    try testing.expectEqualStrings("failed", try code(lost));
    try testing.expectEqual(before, bench.runtime.kernel.fingerprint());

    // The same command goes through once there is room.
    memory.capacity = roomy_len;

    _ = try result(try operator.call("node.append", append));
}

test "a generation whose end the storage does not take is over, and leaves no node" {
    const script = [_]transport.Answer{
        &.{ delta(0, .open, "Good morning."), .{ .chunk = "{\"finished\":{}}\n" } },
        &.{ delta(0, .open, "Good "), .hold },
        &.{ delta(0, .open, "Good evening."), .{ .chunk = "{\"finished\":{}}\n" } },
    };

    var bench: Bench = .init(.{ .script = &script });
    defer bench.deinit();

    const arena = bench.arena.allocator();
    const memory = &bench.runtime.ports.storage.memory;

    var operator: Client = try .open(&bench, .operator);

    const scene = try Scene.set(&operator);
    const before = bench.runtime.kernel.fingerprint();

    memory.capacity = memory.size;

    const finished, const followed = try scene.generate(&operator, scene.root);

    // The one command failed by itself, the other by its own command.
    const canceled, _ = try scene.generate(&operator, scene.root);
    const refused = try operator.call("generation.cancel", .{ .generation = canceled });

    try testing.expectEqualStrings("failed", try code(refused));

    for ([_][]const u8{ finished, canceled }, [_][]const Value{ followed, refused }) |generation, lines| {
        const failed = try events(arena, lines, .@"generation.failed");

        try testing.expectEqual(1, failed.len);
        try testing.expectEqualStrings(generation, (try get(failed[0], &.{"generation"})).string);
        try testing.expectEqualStrings("internal", (try get(failed[0], &.{"category"})).string);
        try testing.expectEqual(.null, try get(failed[0], &.{"node"}));
        try testing.expectEqual(0, (try events(arena, lines, .@"node.added")).len);
        try testing.expectEqual(0, (try events(arena, lines, .@"generation.finished")).len);
        try testing.expectEqual(0, (try events(arena, lines, .@"generation.canceled")).len);
    }

    // Two changes were counted for the tree and none for its clients.
    for (followed) |line| try testing.expectEqual(3, (try get(line, &.{ "params", "seq" })).integer);

    try testing.expectEqual(before, bench.runtime.kernel.fingerprint());
    try testing.expectEqual(0, bench.runtime.calls.count());

    // The chat is free again.
    memory.capacity = roomy_len;

    _, const done = try scene.generate(&operator, scene.root);

    try testing.expectEqual(1, (try events(arena, done, .@"node.added")).len);
}

test "a tree outlives the runtime layer that made it" {
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const script = [_]transport.Answer{&.{ delta(0, .hidden, "She is early."), delta(1, .open, "Good morning."), .{ .chunk = "{\"finished\":{}}\n" } }};

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var tree: []const u8 = undefined;
    var chat: []const u8 = undefined;
    var nodes: []const u8 = undefined;

    {
        var bench: Bench = .init(.{ .storage = .{ .files = try .init(testing.allocator, io, tmp.dir, "data") }, .script = &script });
        defer bench.deinit();

        var operator: Client = try .open(&bench, .operator);

        const scene = try Scene.set(&operator);

        _ = try scene.generate(&operator, scene.root);

        const listed = try result(try operator.call("tree.list", Empty{}));
        const read = try result(try operator.call("chat.read", .{ .chat = scene.chat, .limit = 10 }));

        tree = try arena.allocator().dupe(u8, (try get((try get(listed, &.{"trees"})).array.items[0], &.{"tree"})).string);
        chat = try arena.allocator().dupe(u8, scene.chat);
        nodes = try std.json.Stringify.valueAlloc(arena.allocator(), read, .{});
    }

    var bench: Bench = .init(.{ .storage = .{ .files = try .init(testing.allocator, io, tmp.dir, "data") } });
    defer bench.deinit();

    var operator: Client = try .open(&bench, .operator);

    const read = .{ .chat = chat, .limit = 10 };

    // The tree is known and not open yet.
    const listed = try result(try operator.call("tree.list", Empty{}));
    const trees = (try get(listed, &.{"trees"})).array.items;

    try testing.expectEqual(1, trees.len);
    try testing.expectEqual(0, (try get(listed, &.{"unreadable"})).array.items.len);
    try testing.expectEqualStrings(tree, (try get(trees[0], &.{"tree"})).string);
    try testing.expectEqualStrings("Bo", (try get((try get(trees[0], &.{"participants"})).array.items[1], &.{"name"})).string);
    try testing.expectEqualStrings(chat, (try get((try get(trees[0], &.{"chats"})).array.items[0], &.{"id"})).string);
    try testing.expectEqualStrings("not_found", try code(try operator.call("chat.read", read)));

    // Opening tells nobody of a change, and once more does nothing.
    try testing.expectEqual(1, (try operator.call("tree.open", .{ .tree = tree })).len);

    _ = try result(try operator.call("tree.open", .{ .tree = tree }));

    const again = try result(try operator.call("chat.read", read));

    try testing.expectEqualStrings(nodes, try std.json.Stringify.valueAlloc(arena.allocator(), again, .{}));
}

test "a definition outlives the runtime layer, and its versions are told to the operators" {
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const card = .{ .card = .{ .description = "Высокая.", .greetings = .{.{ .text = "Hello." }} } };

    var definition: []const u8 = undefined;
    var version: []const u8 = undefined;

    {
        var bench: Bench = .init(.{ .storage = .{ .files = try .init(testing.allocator, io, tmp.dir, "data") } });
        defer bench.deinit();

        var operator: Client = try .open(&bench, .operator);

        const scene = try Scene.set(&operator);

        var other: Client = try .open(&bench, .operator);
        var ann: Client = try .open(&bench, .{ .participant = try .fromText(scene.ann) });

        const put = try result(try operator.call("definition.put", .{ .name = "Bo", .body = card }));

        definition = try arena.allocator().dupe(u8, (try get(put, &.{"definition"})).string);
        version = try arena.allocator().dupe(u8, (try get(put, &.{"version"})).string);

        const told = try other.lines();

        try testing.expectEqual(1, told.len);
        try testing.expectEqualStrings("definition.added", (try get(told[0], &.{"method"})).string);
        try testing.expectEqualStrings(version, (try get(told[0], &.{ "params", "data", "version", "id" })).string);
        try testing.expectEqual(0, (try ann.lines()).len);
    }

    var bench: Bench = .init(.{ .storage = .{ .files = try .init(testing.allocator, io, tmp.dir, "data") } });
    defer bench.deinit();

    var operator: Client = try .open(&bench, .operator);

    const listed = try result(try operator.call("definition.list", Empty{}));

    try testing.expectEqualStrings(definition, (try get((try get(listed, &.{"definitions"})).array.items[0], &.{"definition"})).string);

    const read = try result(try operator.call("definition.read", .{ .definition = definition }));
    const body = try get(read, &.{ "version", "body" });

    try testing.expectEqualStrings("Высокая.", (try get(body, &.{ "card", "description" })).string);

    // What was read is what a client puts again, ids and unset members
    // and all.
    const edit = .{ .definition = definition, .expect = version, .name = "Bo", .body = body };
    const second = try result(try operator.call("definition.put", edit));
    const late = try response(try operator.call("definition.put", edit));

    try testing.expectEqualStrings("conflict", (try get(late, &.{ "error", "data", "code" })).string);
    try testing.expectEqualStrings((try get(second, &.{"version"})).string, (try get(late, &.{ "error", "data", "version" })).string);

    const again = try result(try operator.call("definition.read", .{ .definition = definition }));
    const greetings = [_]Value{ body, try get(again, &.{ "version", "body" }) };

    try testing.expectEqualStrings(
        (try get((try get(greetings[0], &.{ "card", "greetings" })).array.items[0], &.{"id"})).string,
        (try get((try get(greetings[1], &.{ "card", "greetings" })).array.items[0], &.{"id"})).string,
    );

    _ = try result(try operator.call("definition.delete", .{ .definition = definition }));

    try testing.expectEqualStrings("not_found", try code(try operator.call("definition.read", .{ .definition = definition })));
    try testing.expectEqualStrings("not_found", try code(try operator.call("definition.delete", .{ .definition = definition })));
}

test "a chat outlives the runtime layer with what it is bound to, and says which version it lacks" {
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();

    // A card, a persona, and a lorebook.
    var references: [3]Reference = undefined;
    var scene: Scene = undefined;
    var tree: []const u8 = undefined;
    var chats: []const u8 = undefined;

    {
        var bench: Bench = .init(.{ .storage = .{ .files = try .init(testing.allocator, io, tmp.dir, "data") } });
        defer bench.deinit();

        var operator: Client = try .open(&bench, .operator);

        const made = try Scene.set(&operator);

        inline for (@typeInfo(Scene).@"struct".field_names) |name| @field(scene, name) = try arena.dupe(u8, @field(made, name));

        inline for (.{ .{ .card = Empty{} }, .{ .persona = Empty{} }, .{ .lorebook = Empty{} } }, &references) |body, *reference| {
            const put: Reference = try .put(&operator, body);

            reference.* = .{ .definition = try arena.dupe(u8, put.definition), .version = try arena.dupe(u8, put.version) };
        }

        _ = try result(try scene.bind(&operator, scene.bo, 3, .{ .character = .{ .card = references[0], .budget = roomy } }));

        const listed = try result(try operator.call("tree.list", Empty{}));

        tree = try arena.dupe(u8, (try get((try get(listed, &.{"trees"})).array.items[0], &.{"tree"})).string);
        chats = try std.json.Stringify.valueAlloc(arena, try get(try result(try operator.call("tree.read", .{ .tree = tree })), &.{"chats"}), .{});
    }

    const script = [_]transport.Answer{&.{ delta(0, .open, "Good morning."), .{ .chunk = "{\"finished\":{}}\n" } }};

    var bench: Bench = .init(.{ .storage = .{ .files = try .init(testing.allocator, io, tmp.dir, "data") }, .script = &script });
    defer bench.deinit();

    var operator: Client = try .open(&bench, .operator);

    _ = try result(try operator.call("tree.open", .{ .tree = tree }));

    const read = try result(try operator.call("tree.read", .{ .tree = tree }));

    try testing.expectEqualStrings(chats, try std.json.Stringify.valueAlloc(arena, try get(read, &.{"chats"}), .{}));

    // Two definitions that the state does not know, in one command.
    const bound = try scene.bind(&operator, scene.ann, null, .{ .human = .{ .persona = references[1], .lorebooks = .{references[2]} } });
    const seq = (try get(bound[0], &.{ "params", "seq" })).integer;

    _ = try result(bound);

    _, const done = try scene.generate(&operator, scene.root);
    const head = (try get((try events(arena, done, .@"node.added"))[0], &.{ "node", "id" })).string;

    // The storage has one that it cannot read, and then none.
    const definitions = bench.runtime.ports.storage.files.dirs.get(.definitions);
    const file = try std.mem.concat(arena, u8, &.{ references[1].definition, ".jsonl" });

    try definitions.writeFile(io, .{ .sub_path = file, .data = "nonsense\n" });
    bench.runtime.kernel.forget(try .fromText(references[1].definition));

    try expectLacks(references[1].version, "damaged", try scene.start(&operator, head));

    try definitions.deleteFile(io, file);

    try expectLacks(references[1].version, "unbound", try scene.start(&operator, head));
    try expectLacks(references[1].version, "not_found", try scene.bind(&operator, scene.ann, seq, .{ .human = .{ .persona = references[1] } }));
}

/// The command was refused with `expected`, for want of `version`.
fn expectLacks(version: []const u8, expected: []const u8, lines: []const Value) !void {
    const data = try get(try response(lines), &.{ "error", "data" });

    try testing.expectEqualStrings(expected, (try get(data, &.{"code"})).string);
    try testing.expectEqualStrings(version, (try get(data, &.{ "needs", "version" })).string);
}

test "a version that the storage does not take is refused, and nobody hears of it" {
    var bench: Bench = .init(.{});
    defer bench.deinit();

    const memory = &bench.runtime.ports.storage.memory;

    var operator: Client = try .open(&bench, .operator);

    const persona = .{ .persona = .{ .description = "Tall." } };
    const first = try result(try operator.call("definition.put", .{ .name = "Ann", .body = persona }));

    const edit = .{
        .definition = (try get(first, &.{"definition"})).string,
        .expect = (try get(first, &.{"version"})).string,
        .name = "Ann",
        .body = persona,
    };

    memory.capacity = memory.size;

    const refused = try operator.call("definition.put", edit);

    try testing.expectEqual(1, refused.len);
    try testing.expectEqualStrings("failed", try code(refused));

    // The version it was made from is still the latest.
    memory.capacity = roomy_len;

    _ = try result(try operator.call("definition.put", edit));
}

test "a tree that cannot be opened is refused by the reason" {
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var bench: Bench = .init(.{ .storage = .{ .files = try .init(testing.allocator, io, tmp.dir, "data") } });
    defer bench.deinit();

    const trees = bench.runtime.ports.storage.files.dirs.get(.trees);

    var operator: Client = try .open(&bench, .operator);

    try trees.writeFile(io, .{ .sub_path = "12121212-1212-1212-1212-121212121212.jsonl", .data = "nonsense\n" });
    try trees.writeFile(io, .{ .sub_path = "13131313-1313-1313-1313-131313131313.jsonl", .data = "{\"format\":\"arxile.tree\",\"version\":9}\n" });

    const cases = [_]struct { []const u8, []const u8 }{
        .{ "11111111-1111-1111-1111-111111111111", "not_found" },
        .{ "12121212-1212-1212-1212-121212121212", "damaged" },
        .{ "13131313-1313-1313-1313-131313131313", "newer" },
    };

    for (cases) |case| {
        const tree, const expected = case;

        try testing.expectEqualStrings(expected, try code(try operator.call("tree.open", .{ .tree = tree })));
    }
}

test "a tree whose file takes no change and cannot be read again stays closed until it can" {
    if (!std.Io.File.Permissions.has_executable_bit) return error.SkipZigTest;

    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var bench: Bench = .init(.{ .storage = .{ .files = try .init(testing.allocator, io, tmp.dir, "data") } });
    defer bench.deinit();

    var operator: Client = try .open(&bench, .operator);

    const scene = try Scene.set(&operator);
    const listed = try result(try operator.call("tree.list", Empty{}));
    const tree = (try get((try get(listed, &.{"trees"})).array.items[0], &.{"tree"})).string;
    const append = .{ .chat = scene.chat, .expect = scene.root, .author = scene.ann, .parts = .{say("Hello.")} };

    const trees = bench.runtime.ports.storage.files.dirs.get(.trees);
    const name = try std.mem.concat(bench.arena.allocator(), u8, &.{ tree, ".jsonl" });

    try trees.setFilePermissions(io, name, .fromMode(0o000), .{});

    try testing.expectEqualStrings("failed", try code(try operator.call("node.append", append)));
    try testing.expectEqualStrings("not_found", try code(try operator.call("node.append", append)));
    try testing.expectEqualStrings("failed", try code(try operator.call("tree.open", .{ .tree = tree })));

    try trees.setFilePermissions(io, name, .fromMode(0o600), .{});

    _ = try result(try operator.call("tree.open", .{ .tree = tree }));
    _ = try result(try operator.call("node.append", append));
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
        delta(0, .open, "Good "),
        delta(0, .open, "morning."),
        .{ .chunk = "{\"finished\":{}}\n" },
    }};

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
                try testing.expectStringStartsWith(whole, try firstText(added[0]));
            }

            tally.abandoned += 1;

            continue;
        }

        // No delta was lost and none was taken twice.
        try testing.expectEqual(1, added.len);
        try testing.expectEqualStrings(whole, try firstText(added[0]));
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

/// The format of a provider, and a model to ask for.
const messages: runtime_zig.Provider = .{
    .format = extensions.anthropic.format,
    .target = .{ .model = "a-model" },
};

/// A length that cuts what `spoken` returns in the middle of its second event.
const mid_event: usize = 150;

/// An answer in that format that stops for `reason`: what the provider
/// took, a thought, and a reply.
fn spoken(comptime reason: []const u8) []const u8 {
    return "data: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":40,\"cache_read_input_tokens\":2}}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"She is early.\"}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"text_delta\",\"text\":\"Good morning.\"}}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"" ++ reason ++ "\"}}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
}

/// An answer in that format whose reply is `text`, as JSON writes it.
fn worded(comptime text: []const u8, comptime reason: []const u8) []const u8 {
    return "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"" ++ text ++ "\"}}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"" ++ reason ++ "\"}}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
}

test "a generation in the format of a provider is read from its stream" {
    const whole = spoken("end_turn");

    const script = [_]transport.Answer{
        // The second chunk begins in the middle of an event.
        &.{ .{ .chunk = whole[0..mid_event] }, .{ .chunk = whole[mid_event..] } },
        &.{.{ .chunk = spoken("max_tokens") }},
        &.{.{ .refuse = .{
            .status = 401,
            .body = "{\"type\":\"error\",\"error\":{\"type\":\"authentication_error\",\"message\":\"No.\"}}",
        } }},
        &.{.{ .refuse = .{ .status = 503, .body = "<html>" } }},
    };

    var bench: Bench = .init(.{ .script = &script, .provider = messages });
    defer bench.deinit();

    const arena = bench.arena.allocator();

    var operator: Client = try .open(&bench, .operator);

    const scene = try Scene.set(&operator);

    const said = try result(try operator.call("node.append", .{
        .chat = scene.chat,
        .expect = scene.root,
        .author = scene.ann,
        .parts = .{say("Hello.")},
    }));

    // The answer becomes a thought and a reply, and tells what it took.
    _, const seen = try scene.generate(&operator, (try get(said, &.{"node"})).string);
    const deltas = try events(arena, seen, .@"generation.delta");
    const added = try events(arena, seen, .@"node.added");
    const parts = (try get(added[0], &.{ "node", "parts" })).array.items;

    try testing.expectEqual(2, deltas.len);
    try testing.expectEqualStrings("She is early.", (try get(deltas[0], &.{"text"})).string);
    try testing.expectEqualStrings("Good morning.", (try get(deltas[1], &.{"text"})).string);
    try testing.expectEqual(2, parts.len);
    try testing.expect((try get(parts[0], &.{"visibility"})).object.get("only") != null);
    try testing.expect((try get(parts[1], &.{"visibility"})).object.get("all") != null);
    try testing.expect(!(try get(added[0], &.{ "node", "incomplete" })).bool);
    try testing.expectEqual(42, (try get(added[0], &.{ "node", "provenance", "input", "reported" })).integer);
    try testing.expectEqualStrings("anthropic", (try get(added[0], &.{ "node", "provenance", "carrier", "format" })).string);
    try testing.expectEqualStrings("a-model", (try get(added[0], &.{ "node", "provenance", "carrier", "model" })).string);
    try testing.expectEqual(1, (try events(arena, seen, .@"generation.finished")).len);

    // The call names its model, takes the reserve of the budget as the
    // limit of the reply, and carries the turn of Ann as one of a user.
    const bodies = &bench.runtime.ports.transport.scripted.bodies;

    try testing.expect(std.mem.find(u8, bodies.items[0], "\"model\":\"a-model\",\"max_tokens\":1024,") != null);
    try testing.expect(std.mem.find(u8, bodies.items[0], "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"Hello.\"}]}") != null);

    // A reply cut at its limit finishes, and its node says it was cut.
    const reply = (try get(added[0], &.{ "node", "id" })).string;

    _, const cut = try scene.generate(&operator, reply);
    const kept = try events(arena, cut, .@"node.added");

    try testing.expectEqual(1, (try events(arena, cut, .@"generation.finished")).len);
    try testing.expectEqual(0, (try events(arena, cut, .@"generation.failed")).len);
    try testing.expect((try get(kept[0], &.{ "node", "incomplete" })).bool);

    // Its request carried the reply before it as the speaker's, without
    // the thought, and was closed, since it ended with that reply.
    try testing.expect(std.mem.find(u8, bodies.items[1], "{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"Good morning.\"}]}") != null);
    try testing.expect(std.mem.find(u8, bodies.items[1], "She is early.") == null);
    try testing.expect(std.mem.find(u8, bodies.items[1], extensions.transcript.closing) != null);

    // An answer that is no success fails by what its body says, and by
    // its status where the body says nothing.
    const head = (try get(kept[0], &.{ "node", "id" })).string;

    for ([_][]const u8{ "auth", "unavailable" }) |category| {
        _, const refused = try scene.generate(&operator, head);
        const failed = try events(arena, refused, .@"generation.failed");

        try testing.expectEqual(1, failed.len);
        try testing.expectEqualStrings(category, (try get(failed[0], &.{"category"})).string);
        try testing.expectEqual(0, (try events(arena, refused, .@"node.added")).len);
        try testing.expectEqual(0, bench.runtime.calls.count());
    }
}

test "a reply that the provider went on in is joined in the place of the whitespace it was not sent" {
    const script = [_]transport.Answer{
        &.{.{ .chunk = worded("Good \\n", "max_tokens") }},
        &.{.{ .chunk = worded(" morning.", "end_turn") }},
        &.{.{ .chunk = worded("Sit.", "end_turn") }},
    };

    var bench: Bench = .init(.{ .script = &script, .provider = .{
        .format = messages.format,
        .target = .{ .model = "a-model", .quirks = .{ .prefill = true } },
    } });
    defer bench.deinit();

    const arena = bench.arena.allocator();

    var operator: Client = try .open(&bench, .operator);

    const scene = try Scene.set(&operator);

    var head = scene.root;
    var resumes: [script.len]Value = undefined;
    var nodes: [script.len][]const u8 = undefined;

    for (&nodes, &resumes) |*node, *resumed| {
        _, const seen = try scene.generate(&operator, head);
        const added = (try events(arena, seen, .@"node.added"))[0];

        node.* = (try get(added, &.{ "node", "id" })).string;
        resumed.* = try get(added, &.{ "node", "provenance", "resumes" });
        head = node.*;
    }

    // The second request ended with the first reply, and the third holds
    // the two as one text.
    const bodies = bench.runtime.ports.transport.scripted.bodies.items;

    try testing.expectEqual(.null, resumes[0]);
    try testing.expectEqualStrings(nodes[0], resumes[1].string);
    try testing.expectEqual(.null, resumes[2]);
    try testing.expectStringEndsWith(bodies[1], "{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"Good\"}]}]}");
    try testing.expect(std.mem.find(u8, bodies[2], "[{\"type\":\"text\",\"text\":\"Good morning.\"}]") != null);
}

test "a stream that ends ends its generation as the format of the provider says" {
    const said = "data: {\"choices\":[{\"delta\":{\"content\":\"Good morning.\"}}]}\n\n";

    const script = [_]transport.Answer{
        // A server that names the reason of the stop and marks no end.
        &.{.{ .chunk = said ++ "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" }},
        // One that went away in the middle of its answer.
        &.{.{ .chunk = said ++ "data: {\"choices\":[{\"delta\":{\"content\":\" Sit" }},
    };

    var bench: Bench = .init(.{ .script = &script, .provider = .{
        .format = extensions.chat_completions.format,
        .target = .{ .model = "a-model" },
    } });
    defer bench.deinit();

    const arena = bench.arena.allocator();

    var operator: Client = try .open(&bench, .operator);

    const scene = try Scene.set(&operator);

    _, const whole = try scene.generate(&operator, scene.root);
    const added = try events(arena, whole, .@"node.added");

    try testing.expectEqual(1, (try events(arena, whole, .@"generation.finished")).len);
    try testing.expect(!(try get(added[0], &.{ "node", "incomplete" })).bool);

    _, const cut = try scene.generate(&operator, (try get(added[0], &.{ "node", "id" })).string);
    const failed = try events(arena, cut, .@"generation.failed");
    const kept = try events(arena, cut, .@"node.added");

    try testing.expectEqual(1, failed.len);
    try testing.expectEqualStrings("invalid_response", (try get(failed[0], &.{"category"})).string);
    try testing.expectEqual(1, kept.len);
    try testing.expect((try get(kept[0], &.{ "node", "incomplete" })).bool);
    try testing.expectEqual(0, bench.runtime.calls.count());
}

test "an answer is read in the format its request was written in" {
    const whole = spoken("end_turn");

    const script = [_]transport.Answer{
        &.{ .{ .chunk = whole[0..mid_event] }, .hold, .{ .chunk = whole[mid_event..] } },
        &.{ .hold, .{ .refuse = .{
            .status = 500,
            .body = "{\"type\":\"error\",\"error\":{\"type\":\"authentication_error\",\"message\":\"No.\"}}",
        } } },
        // An answer in the other format, whose stream ends without a mark.
        &.{ .{ .chunk = "data: {\"choices\":[{\"delta\":{\"content\":\"Sit.\"},\"finish_reason\":\"stop\"}]}\n\n" }, .hold },
    };

    var bench: Bench = .init(.{ .script = &script, .provider = messages });
    defer bench.deinit();

    const arena = bench.arena.allocator();

    var operator: Client = try .open(&bench, .operator);

    const scene = try Scene.set(&operator);

    // The host turns to another format while an answer is on its way, and
    // the next command lets the answer go on.
    const other: runtime_zig.Provider = .{ .format = extensions.chat_completions.format, .target = messages.target };
    const command = .{ .chat = scene.chat, .limit = 1 };

    _ = try scene.generate(&operator, scene.root);

    bench.runtime.provider = other;

    _ = try operator.call("chat.read", command);

    try bench.runtime.pump();

    const read = try operator.lines();
    const added = try events(arena, read, .@"node.added");

    try testing.expectEqual(1, (try events(arena, read, .@"generation.finished")).len);
    try testing.expectEqual(1, added.len);

    bench.runtime.provider = messages;

    _ = try scene.generate(&operator, (try get(added[0], &.{ "node", "id" })).string);

    bench.runtime.provider = other;

    _ = try operator.call("chat.read", command);

    try bench.runtime.pump();

    const refused = try events(arena, try operator.lines(), .@"generation.failed");

    // Only the format of the request knows the name of this fault, and the
    // status says something else.
    try testing.expectEqualStrings("auth", (try get(refused[0], &.{"category"})).string);

    _ = try scene.generate(&operator, (try get(added[0], &.{ "node", "id" })).string);

    bench.runtime.provider = messages;

    _ = try operator.call("chat.read", command);

    try bench.runtime.pump();

    // A stream that only stops is whole in the one format and cut in the
    // other.
    try testing.expectEqual(1, (try events(arena, try operator.lines(), .@"generation.finished")).len);
}

/// What a client sends to a runtime layer whose clock starts at `began` and
/// whose entropy is that of `seed`: a tree, a turn of Ann, and a generation
/// as Bo, who is bound to a budget. The ids follow from both, so the
/// commands can name them.
const asked =
    \\{"jsonrpc":"2.0","id":1,"method":"hello","params":{"versions":[0]}}
    \\{"jsonrpc":"2.0","id":2,"method":"tree.create","params":{"participants":[{"kind":"human","name":"Ann"},{"kind":"character","name":"Bo"}],"chat":"main"}}
    \\{"jsonrpc":"2.0","id":3,"method":"node.append","params":{"chat":"018bcfe5-6802-7aff-8b3b-b02d9d1fb343","expect":"018bcfe5-6802-7223-b604-aa90bab2c77d","author":"018bcfe5-6802-7607-9693-6dfb8ee6c11b","parts":[{"visibility":{"all":{}},"content":{"text":"Hello."}}]}}
    \\{"jsonrpc":"2.0","id":4,"method":"chat.bind","params":{"chat":"018bcfe5-6802-7aff-8b3b-b02d9d1fb343","participant":"018bcfe5-6802-7d17-b151-fa1e527793bb","binding":{"character":{"budget":{"window":8192,"reserve":1024}}}}}
    \\{"jsonrpc":"2.0","id":5,"method":"generation.start","params":{"chat":"018bcfe5-6802-7aff-8b3b-b02d9d1fb343","expect":"018bcfe5-6803-7e44-9938-abf39baa97e9","as":"018bcfe5-6802-7d17-b151-fa1e527793bb"}}
    \\
;

test "a call beyond the bound of the host fails its generation as unavailable" {
    // Nothing is called, so nobody need be at the address.
    var bench: Bench = .init(.{
        .transport = .{ .http = .init(testing.allocator, testing.io, try .init("http://127.0.0.1:9", null, null), .{ .calls = 0 }) },
        .provider = messages,
    });
    defer bench.deinit();

    const lines = try bench.serveAsked();

    try testing.expect(std.mem.find(u8, lines, "\"id\":5,\"result\":{\"generation\":") != null);
    try testing.expect(std.mem.find(u8, lines, "\"method\":\"generation.failed\"") != null);
    try testing.expect(std.mem.find(u8, lines, "\"category\":\"unavailable\"") != null);
    try testing.expectEqual(0, bench.runtime.calls.count());
}

test "a call that would leave its endpoint fails its generation as internal, and nothing is sent" {
    const Straying = struct {
        fn encode(
            arena: Allocator,
            target: effects.format.Target,
            request: effects.Request.Generate,
        ) Allocator.Error!effects.format.Call {
            var call = try messages.format.encode(arena, target, request);

            call.path = ".example.org/v1/messages";

            return call;
        }
    };

    var provider = messages;

    provider.format.encode = Straying.encode;

    // Nothing is called, so nobody need be at the address.
    var bench: Bench = .init(.{
        .transport = .{ .http = .init(testing.allocator, testing.io, try .init("http://127.0.0.1:9", "secret", null), .{}) },
        .provider = provider,
    });
    defer bench.deinit();

    const lines = try bench.serveAsked();

    try testing.expect(std.mem.find(u8, lines, "\"id\":5,\"result\":{\"generation\":") != null);
    try testing.expect(std.mem.find(u8, lines, "\"category\":\"internal\"") != null);
    try testing.expectEqual(0, bench.runtime.calls.count());
    try testing.expect(!bench.runtime.calling());
}

test "a generation is carried to a provider over HTTP and back" {
    const io = testing.io;

    var peer: Peer = undefined;

    try peer.start(io, &.{.{ .say = spoken("end_turn") }});
    defer peer.deinit();

    var bench: Bench = .init(.{
        .transport = .{ .http = .init(testing.allocator, io, try .init(peer.address, "secret", null), .{
            .silence = .fromSeconds(5),
        }) },
        .provider = messages,
    });
    defer bench.deinit();

    // The stream of the client ends with the command that starts the
    // generation, and the client is served until its answer has arrived.
    const lines = try bench.serveAsked();

    try testing.expect(std.mem.find(u8, lines, "\"id\":5,\"result\":{\"generation\":") != null);
    try testing.expect(std.mem.find(u8, lines, "\"text\":\"She is early.\"") != null);
    try testing.expect(std.mem.find(u8, lines, "\"text\":\"Good morning.\"") != null);
    try testing.expect(std.mem.find(u8, lines, "\"input\":{\"estimate\":31,\"reported\":42,") != null);
    try testing.expect(std.mem.find(u8, lines, "\"method\":\"generation.finished\"") != null);
    try testing.expect(std.mem.find(u8, lines, "generation.failed") == null);

    peer.stop();

    try testing.expectEqualStrings("/v1/messages", peer.seen.target);
    try testing.expectEqualStrings("secret", peer.seen.key.?);
    try testing.expect(std.mem.find(u8, peer.seen.body, "\"model\":\"a-model\",\"max_tokens\":1024,\"stream\":true") != null);
    try testing.expect(std.mem.find(u8, peer.seen.body, "\"text\":\"Hello.\"") != null);
}

test "a message has the name on a card, which is kept in memory until it is removed" {
    var bench: Bench = .init(.{});
    defer bench.deinit();

    var operator: Client = try .open(&bench, .operator);

    const scene = try Scene.set(&operator);
    const card: Reference = try .put(&operator, .{ .card = .{ .nickname = "Bobby" } });
    const bodies = &bench.runtime.shelf.bodies;

    _ = try result(try scene.bind(&operator, scene.bo, 3, .{ .character = .{ .card = card, .budget = roomy } }));

    try testing.expectEqualStrings("Hello, Bobby.", try scene.greet(&operator, "Hello, {{char}}."));
    try testing.expectEqual(1, bodies.count());

    _ = try result(try operator.call("definition.delete", .{ .definition = card.definition }));

    try testing.expectEqual(0, bodies.count());
}

test "the definitions of a chat reach the provider, and are read from the storage once" {
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const script = [_]transport.Answer{ &.{.{ .chunk = spoken("end_turn") }}, &.{.{ .chunk = spoken("end_turn") }} };

    var bench: Bench = .init(.{
        .storage = .{ .files = try .init(testing.allocator, io, tmp.dir, "data") },
        .script = &script,
        .provider = messages,
    });
    defer bench.deinit();

    const arena = bench.arena.allocator();

    var operator: Client = try .open(&bench, .operator);

    const scene = try Scene.set(&operator);

    var references: [4]Reference = undefined;

    inline for (.{
        .{ .card = .{ .nickname = "Bobby", .description = "{{char}} is tall." } },
        .{ .persona = .{ .description = "{{user}} is early." } },
        .{ .prompt = .{ .parts = .{
            .{ .what = .{ .text = .{ .text = "Play {{char}}." } } },
            .{ .what = .{ .slot = "description" } },
            .{ .what = .{ .slot = "persona" } },
            .{ .what = .{ .slot = "history" } },
            .{ .what = .{ .text = .{ .text = "It rains." } }, .depth = 1 },
        } } },
        .{ .parameters = .{ .stop = .{"\n{{user}}:"} } },
    }, &references) |body, *reference| reference.* = try .put(&operator, body);

    const card, const persona, const prompt, const parameters = references;

    _ = try result(try scene.bind(&operator, scene.ann, null, .{ .human = .{ .persona = persona } }));
    _ = try result(try scene.bind(&operator, scene.bo, 3, .{ .character = .{ .card = card, .prompt = prompt, .parameters = parameters, .budget = roomy } }));

    var head = scene.root;

    for ([_]struct { []const u8, []const u8 }{ .{ scene.bo, "{{char}} nods at {{user}}." }, .{ scene.ann, "Hello, {{char}}." } }) |said| {
        const author, const text = said;
        const appended = try result(try operator.call("node.append", .{ .chat = scene.chat, .expect = head, .author = author, .parts = .{say(text)} }));

        head = (try get(appended, &.{"node"})).string;
    }

    _, const seen = try scene.generate(&operator, head);

    head = (try get((try events(arena, seen, .@"node.added"))[0], &.{ "node", "id" })).string;

    const bodies = &bench.runtime.ports.transport.scripted.bodies;

    const opening = "{\"model\":\"a-model\",\"max_tokens\":1024,\"stream\":true,\"system\":\"Play Bobby.\\n\\nBobby is tall.\\n\\nAnn is early.\",\"messages\":[" ++
        "{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"Bobby nods at Ann.\"}]}," ++
        "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"";

    try testing.expectEqualStrings(
        opening ++ "It rains.\"},{\"type\":\"text\",\"text\":\"Hello, Bobby.\"}]}],\"stop_sequences\":[\"\\nAnn:\"]}",
        bodies.items[0],
    );

    // What was read stays, whatever becomes of the file.
    const definitions = bench.runtime.ports.storage.files.dirs.get(.definitions);

    for (references) |reference| {
        try definitions.writeFile(io, .{ .sub_path = try std.mem.concat(arena, u8, &.{ reference.definition, ".jsonl" }), .data = "nonsense\n" });
    }

    _, const again = try scene.generate(&operator, head);

    try testing.expectEqual(1, (try events(arena, again, .@"generation.finished")).len);

    // The next request begins as this one did, up to where its tail stood,
    // and has its own tail before the reply since.
    try testing.expectStringStartsWith(bodies.items[1], opening ++ "Hello, Bobby.\"},{\"type\":\"text\",\"text\":\"It rains.\"}]},");

    // A run after this one finds what the files hold by then.
    bench.runtime.shelf.drop(try .fromText(card.definition), null);

    head = (try get((try events(arena, again, .@"node.added"))[0], &.{ "node", "id" })).string;

    try expectLacks(card.version, "damaged", try scene.start(&operator, head));
}

test "a generation whose definitions take more memory than the host gives them is refused as full" {
    var bench: Bench = .init(.{ .options = .{ .bodies_len = 1 } });
    defer bench.deinit();

    var operator: Client = try .open(&bench, .operator);

    const scene = try Scene.set(&operator);
    const card: Reference = try .put(&operator, .{ .card = .{ .nickname = "Bobby" } });

    _ = try result(try scene.bind(&operator, scene.bo, 3, .{ .character = .{ .card = card, .budget = roomy } }));

    try expectLacks(card.version, "full", try scene.start(&operator, scene.root));

    // A message that names Bo is not refused for that.
    try testing.expectEqualStrings("Hello, Bo.", try scene.greet(&operator, "Hello, {{char}}."));
}
