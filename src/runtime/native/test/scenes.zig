// SPDX-License-Identifier: MPL-2.0

//! The runtime layer driven as a host drives it, with a clock, an entropy,
//! and a transport that the test fixes, and the scene that most tests set on
//! it. A client here is a connection whose lines the test writes and reads
//! as JSON.

const std = @import("std");
const extensions = @import("extensions");
const kernel_zig = @import("kernel");
const protocol = @import("protocol");

const Storage = @import("../port/storage.zig").Storage;
const Transport = @import("../port/transport.zig").Transport;
const runtime_zig = @import("../runtime.zig");
const serve = @import("../serve.zig").serve;
const transport = @import("../port/transport/scripted.zig");

const Allocator = std.mem.Allocator;
const Runtime = runtime_zig.Runtime;
const Value = std.json.Value;
const testing = std.testing;

/// A budget that no test here fills.
pub const roomy: protocol.model.Budget = .{ .window = 1 << 20, .reserve = 1 << 10 };

/// The bytes of a storage that no test here fills.
pub const roomy_len: usize = 1 << 20;

/// Where the clock of a test starts, in milliseconds since the Unix epoch,
/// and the seed of its entropy. The ids in `asked` follow from the two.
const began: i64 = 1_700_000_000_000;
const seed: u64 = 1;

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

/// A storage in files under `tmp`, as each run of a test opens it.
pub fn files(tmp: testing.TmpDir) !Storage {
    return .{ .files = try .init(testing.allocator, testing.io, tmp.dir, "data") };
}

pub const Bench = struct {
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

    pub fn init(setup: Setup) Bench {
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

    pub fn deinit(bench: *Bench) void {
        bench.runtime.deinit();
        bench.arena.deinit();
    }

    /// Serves a client that sends `asked`, and returns the lines it is
    /// given until its generation has ended.
    pub fn serveAsked(bench: *Bench) ![]const u8 {
        var reader: std.Io.Reader = .fixed(asked);
        var written: std.Io.Writer.Allocating = .init(bench.arena.allocator());

        try serve(&bench.runtime, .operator, &reader, &written.writer);

        return written.writer.buffered();
    }
};

pub const Client = struct {
    bench: *Bench,
    connection: kernel_zig.ConnectionId,
    /// Everything the runtime layer wrote to the client.
    written: *std.Io.Writer.Allocating,
    /// How much of it the test has read.
    read: usize = 0,
    /// The id of the last request.
    sent: i64 = 0,

    pub fn open(bench: *Bench, role: protocol.model.Role) !Client {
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
            .jsonrpc = protocol.wire.jsonrpc,
            .id = client.sent,
            .method = method,
            .params = params,
        }, .{});

        try client.bench.runtime.receive(client.connection, line);
    }

    /// Sends a command and returns the lines it brought: its events, then
    /// its response, then what its effects brought right away.
    pub fn call(client: *Client, method: []const u8, params: anytype) ![]const Value {
        try client.send(method, params);

        return client.lines();
    }

    /// The lines that arrived since the last reading.
    pub fn lines(client: *Client) ![]const Value {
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
pub const Scene = struct {
    tree: []const u8,
    root: []const u8,
    chat: []const u8,
    ann: []const u8,
    bo: []const u8,

    /// The number of the change that bound Bo, the last one of the scene.
    pub const bound: i64 = 3;

    pub fn set(operator: *Client) !Scene {
        const created = try result(try operator.call("tree.create", .{
            .participants = .{
                .{ .kind = "human", .name = "Ann" },
                .{ .kind = "character", .name = "Bo" },
            },
            .chat = "main",
        }));

        const participants = (try get(created, &.{"participants"})).array.items;

        const scene: Scene = .{
            .tree = (try get(created, &.{"tree"})).string,
            .root = (try get(created, &.{"root"})).string,
            .chat = (try get(created, &.{"chat"})).string,
            .ann = participants[0].string,
            .bo = participants[1].string,
        };

        _ = try result(try scene.bind(operator, scene.bo, null, .{ .character = .{ .budget = roomy } }));

        return scene;
    }

    /// Binds `participant`, whose binding the change `expect` set.
    pub fn bind(scene: Scene, operator: *Client, participant: []const u8, expect: ?i64, binding: anytype) ![]const Value {
        return operator.call("chat.bind", .{
            .chat = scene.chat,
            .participant = participant,
            .expect = expect,
            .binding = binding,
        });
    }

    /// Says `text` as `author` at `head`.
    pub fn say(scene: Scene, client: *Client, head: []const u8, author: []const u8, text: []const u8) ![]const Value {
        return client.call("node.append", .{
            .chat = scene.chat,
            .expect = head,
            .author = author,
            .parts = .{.{ .visibility = .{ .all = Empty{} }, .content = .{ .text = text } }},
        });
    }

    /// Says `text` as Ann at the root, and returns what the client is told
    /// of the node.
    pub fn greet(scene: Scene, client: *Client, text: []const u8) !Value {
        const added = try events(client.bench.arena.allocator(), try scene.say(client, scene.root, scene.ann, text), .@"node.added");

        return added[0];
    }

    /// Starts a generation as Bo at `head`.
    pub fn start(scene: Scene, operator: *Client, head: []const u8) ![]const Value {
        return operator.call("generation.start", .{ .chat = scene.chat, .expect = head, .as = scene.bo });
    }

    /// Starts a generation as Bo at `head` and carries it forward.
    /// Returns its id and the lines that followed its start.
    pub fn generate(scene: Scene, operator: *Client, head: []const u8) !struct { []const u8, []const Value } {
        const started = try result(try scene.start(operator, head));

        try operator.bench.runtime.pump();

        return .{ (try get(started, &.{"generation"})).string, try operator.lines() };
    }
};

/// A version of a definition, as a command names it.
pub const Reference = struct {
    definition: []const u8,
    version: []const u8,

    /// Puts a definition whose first version holds `body`.
    pub fn put(operator: *Client, body: anytype) !Reference {
        const made = try result(try operator.call("definition.put", .{ .name = "One", .body = body }));

        return .{ .definition = (try get(made, &.{"definition"})).string, .version = (try get(made, &.{"version"})).string };
    }
};

/// The form of a command without members, and of a variant without a
/// payload.
pub const Empty = struct {};

/// The strings of `value`, a `Scene` or a `Reference`, in `arena`, for a
/// test that goes on after its bench.
pub fn kept(arena: Allocator, value: anytype) Allocator.Error!@TypeOf(value) {
    var made = value;

    inline for (@typeInfo(@TypeOf(value)).@"struct".field_names) |name| @field(made, name) = try arena.dupe(u8, @field(value, name));

    return made;
}

pub fn delta(comptime part: u32, comptime kind: enum { hidden, open }, comptime text: []const u8) transport.Step {
    return .{ .chunk = std.fmt.comptimePrint(
        "{{\"delta\":{{\"part\":{d},\"hidden\":{},\"text\":\"{s}\"}}}}\n",
        .{ part, kind == .hidden, text },
    ) };
}

/// The item that ends an answer.
pub const end: transport.Step = .{ .chunk = "{\"finished\":{}}\n" };

/// The format of a provider, and a model to ask for.
pub const messages: runtime_zig.Provider = .{
    .format = extensions.anthropic.format,
    .target = .{ .model = "a-model" },
};

/// An answer in that format that stops for `reason`: what the provider
/// took, which is forty-two tokens in two counts, a thought, and a reply.
pub fn spoken(comptime reason: []const u8) []const u8 {
    return "data: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":40,\"cache_read_input_tokens\":2}}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"She is early.\"}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"text_delta\",\"text\":\"Good morning.\"}}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"" ++ reason ++ "\"}}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
}

/// The member of `value` at the end of `path`.
pub fn get(value: Value, path: []const []const u8) !Value {
    var at = value;

    for (path) |name| {
        if (at != .object) return error.TestExpectedEqual;

        at = at.object.get(name) orelse return error.TestExpectedEqual;
    }

    return at;
}

/// The response among `lines`: the one line that carries the id of a request.
pub fn response(lines: []const Value) !Value {
    for (lines) |line| {
        if (line.object.get("id") != null) return line;
    }

    return error.TestExpectedEqual;
}

/// The result of the response among `lines`.
pub fn result(lines: []const Value) !Value {
    return get(try response(lines), &.{"result"});
}

/// The code of the failure among `lines`.
pub fn code(lines: []const Value) ![]const u8 {
    return (try get(try response(lines), &.{ "error", "data", "code" })).string;
}

/// The command was refused with `expected`, for want of `version`.
pub fn expectLacks(version: []const u8, expected: []const u8, lines: []const Value) !void {
    const data = try get(try response(lines), &.{ "error", "data" });

    try testing.expectEqualStrings(expected, (try get(data, &.{"code"})).string);
    try testing.expectEqualStrings(version, (try get(data, &.{ "needs", "version" })).string);
}

/// The data of each event of one name among `lines`, in their order.
pub fn events(arena: Allocator, lines: []const Value, name: protocol.event.Name) ![]const Value {
    var found: std.ArrayList(Value) = .empty;

    for (lines) |line| {
        const method = line.object.get("method") orelse continue;

        if (std.mem.eql(u8, method.string, @tagName(name))) try found.append(arena, try get(line, &.{ "params", "data" }));
    }

    return found.items;
}

/// The id of the node that `added` tells of.
pub fn idOf(added: Value) ![]const u8 {
    return (try get(added, &.{ "node", "id" })).string;
}

/// The text of the first part of that node.
pub fn textOf(added: Value) ![]const u8 {
    const parts = (try get(added, &.{ "node", "parts" })).array.items;

    return (try get(parts[0], &.{ "content", "text" })).string;
}
