// SPDX-License-Identifier: MPL-2.0

//! A generation in the format of a provider, from its request to the end of
//! its answer, over a script and over HTTP.

const std = @import("std");
const effects = @import("effects");
const extensions = @import("extensions");
const protocol = @import("protocol");

const Peer = @import("../port/transport/peer.zig").Peer;
const Provider = @import("../runtime.zig").Provider;
const scenes = @import("scenes.zig");
const transport = @import("../port/transport/scripted.zig");

const Allocator = std.mem.Allocator;
const Bench = scenes.Bench;
const Client = scenes.Client;
const Scene = scenes.Scene;
const Value = std.json.Value;
const events = scenes.events;
const get = scenes.get;
const idOf = scenes.idOf;
const messages = scenes.messages;
const spoken = scenes.spoken;
const testing = std.testing;

/// A length that cuts what `spoken` returns in the middle of its second event.
const mid_event: usize = std.mem.find(u8, spoken("end_turn"), "thinking_delta").?;

/// An address at which nobody need be, for a call that is never made.
const nowhere = "http://127.0.0.1:9";

/// How the reply to the last command that `serveAsked` sends begins, once its
/// generation has started.
const started = "\"id\":5,\"result\":{\"generation\":";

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

    const said = try scene.greet(&operator, "Hello.");

    // The answer becomes a thought and a reply, and tells what it took.
    _, const seen = try scene.generate(&operator, try idOf(said));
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
    _, const cut = try scene.generate(&operator, try idOf(added[0]));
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
    const head = try idOf(kept[0]);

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

        node.* = try idOf(added);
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

    _, const cut = try scene.generate(&operator, try idOf(added[0]));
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
    const other: Provider = .{ .format = extensions.chat_completions.format, .target = messages.target };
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

    _ = try scene.generate(&operator, try idOf(added[0]));

    bench.runtime.provider = other;

    _ = try operator.call("chat.read", command);

    try bench.runtime.pump();

    const refused = try events(arena, try operator.lines(), .@"generation.failed");

    // Only the format of the request knows the name of this fault, and the
    // status says something else.
    try testing.expectEqualStrings("auth", (try get(refused[0], &.{"category"})).string);

    _ = try scene.generate(&operator, try idOf(added[0]));

    bench.runtime.provider = messages;

    _ = try operator.call("chat.read", command);

    try bench.runtime.pump();

    // A stream that only stops is whole in the one format and cut in the
    // other.
    try testing.expectEqual(1, (try events(arena, try operator.lines(), .@"generation.finished")).len);
}

test "a call beyond the bound of the host fails its generation as unavailable" {
    var bench: Bench = .init(.{
        .transport = .{ .http = .init(testing.allocator, testing.io, try .init(nowhere, null, null), .{ .calls = 0 }) },
        .provider = messages,
    });
    defer bench.deinit();

    const lines = try bench.serveAsked();

    try testing.expect(std.mem.find(u8, lines, started) != null);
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

    var bench: Bench = .init(.{
        .transport = .{ .http = .init(testing.allocator, testing.io, try .init(nowhere, "secret", null), .{}) },
        .provider = provider,
    });
    defer bench.deinit();

    const lines = try bench.serveAsked();

    try testing.expect(std.mem.find(u8, lines, started) != null);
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

    try testing.expect(std.mem.find(u8, lines, started) != null);
    try testing.expect(std.mem.find(u8, lines, "\"text\":\"She is early.\"") != null);
    try testing.expect(std.mem.find(u8, lines, "\"text\":\"Good morning.\"") != null);
    try testing.expect(std.mem.find(u8, lines, "\"method\":\"generation.finished\"") != null);
    try testing.expect(std.mem.find(u8, lines, @tagName(protocol.event.Name.@"generation.failed")) == null);

    // Seven tokens for "Hello.", and twenty-four for the longest turn that
    // the format may add.
    try testing.expect(std.mem.find(u8, lines, "\"input\":{\"estimate\":31,\"reported\":42,") != null);

    peer.stop();

    try testing.expectEqualStrings("/v1/messages", peer.seen.target);
    try testing.expectEqualStrings("secret", peer.seen.key.?);
    try testing.expect(std.mem.find(u8, peer.seen.body, "\"model\":\"a-model\",\"max_tokens\":1024,\"stream\":true") != null);
    try testing.expect(std.mem.find(u8, peer.seen.body, "\"text\":\"Hello.\"") != null);
}
