// SPDX-License-Identifier: MPL-2.0

//! What the storage keeps from one run to the next, what becomes of a change
//! that it does not take, and what of it stays in memory.

const std = @import("std");

const scenes = @import("scenes.zig");
const transport = @import("../port/transport/scripted.zig");

const Bench = scenes.Bench;
const Client = scenes.Client;
const Empty = scenes.Empty;
const Reference = scenes.Reference;
const Scene = scenes.Scene;
const Value = std.json.Value;
const code = scenes.code;
const delta = scenes.delta;
const end = scenes.end;
const events = scenes.events;
const expectLacks = scenes.expectLacks;
const files = scenes.files;
const get = scenes.get;
const idOf = scenes.idOf;
const kept = scenes.kept;
const messages = scenes.messages;
const response = scenes.response;
const result = scenes.result;
const roomy = scenes.roomy;
const roomy_len = scenes.roomy_len;
const spoken = scenes.spoken;
const testing = std.testing;
const textOf = scenes.textOf;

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

    memory.capacity = memory.size;

    const lost = try scene.say(&operator, scene.root, scene.ann, "Hello.");

    try testing.expectEqual(1, lost.len);
    try testing.expectEqualStrings("failed", try code(lost));
    try testing.expectEqual(before, bench.runtime.kernel.fingerprint());

    // The same command goes through once there is room.
    memory.capacity = roomy_len;

    _ = try result(try scene.say(&operator, scene.root, scene.ann, "Hello."));
}

test "a generation whose end the storage does not take is over, and leaves no node" {
    const script = [_]transport.Answer{
        &.{ delta(0, .open, "Good morning."), end },
        &.{ delta(0, .open, "Good "), .hold },
        &.{ delta(0, .open, "Good evening."), end },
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
    for (followed) |line| try testing.expectEqual(Scene.bound, (try get(line, &.{ "params", "seq" })).integer);

    try testing.expectEqual(before, bench.runtime.kernel.fingerprint());
    try testing.expectEqual(0, bench.runtime.calls.count());

    // The chat is free again.
    memory.capacity = roomy_len;

    _, const done = try scene.generate(&operator, scene.root);

    try testing.expectEqual(1, (try events(arena, done, .@"node.added")).len);
}

test "a version that the storage does not take is refused, and nobody hears of it" {
    var bench: Bench = .init(.{});
    defer bench.deinit();

    const memory = &bench.runtime.ports.storage.memory;

    var operator: Client = try .open(&bench, .operator);

    const persona = .{ .persona = .{ .description = "Tall." } };
    const first: Reference = try .put(&operator, persona);
    const edit = .{ .definition = first.definition, .expect = first.version, .name = "Two", .body = persona };

    memory.capacity = memory.size;

    const refused = try operator.call("definition.put", edit);

    try testing.expectEqual(1, refused.len);
    try testing.expectEqualStrings("failed", try code(refused));

    // The version it was made from is still the latest.
    memory.capacity = roomy_len;

    _ = try result(try operator.call("definition.put", edit));
}

test "a tree outlives the runtime layer that made it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const script = [_]transport.Answer{&.{ delta(0, .hidden, "She is early."), delta(1, .open, "Good morning."), end }};

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var scene: Scene = undefined;
    var nodes: []const u8 = undefined;

    {
        var bench: Bench = .init(.{ .storage = try files(tmp), .script = &script });
        defer bench.deinit();

        var operator: Client = try .open(&bench, .operator);

        scene = try kept(arena.allocator(), try Scene.set(&operator));

        _ = try scene.generate(&operator, scene.root);

        const read = try result(try operator.call("chat.read", .{ .chat = scene.chat, .limit = 10 }));

        nodes = try std.json.Stringify.valueAlloc(arena.allocator(), read, .{});
    }

    var bench: Bench = .init(.{ .storage = try files(tmp) });
    defer bench.deinit();

    var operator: Client = try .open(&bench, .operator);

    const open = .{ .tree = scene.tree };
    const read = .{ .chat = scene.chat, .limit = 10 };

    // The tree is known and not open yet.
    const listed = try result(try operator.call("tree.list", Empty{}));
    const trees = (try get(listed, &.{"trees"})).array.items;

    try testing.expectEqual(1, trees.len);
    try testing.expectEqual(0, (try get(listed, &.{"unreadable"})).array.items.len);
    try testing.expectEqualStrings(scene.tree, (try get(trees[0], &.{"tree"})).string);
    try testing.expectEqualStrings("Bo", (try get((try get(trees[0], &.{"participants"})).array.items[1], &.{"name"})).string);
    try testing.expectEqualStrings(scene.chat, (try get((try get(trees[0], &.{"chats"})).array.items[0], &.{"id"})).string);
    try testing.expectEqualStrings("not_found", try code(try operator.call("chat.read", read)));

    // Opening tells nobody of a change, and once more does nothing.
    try testing.expectEqual(1, (try operator.call("tree.open", open)).len);

    _ = try result(try operator.call("tree.open", open));

    const again = try result(try operator.call("chat.read", read));

    try testing.expectEqualStrings(nodes, try std.json.Stringify.valueAlloc(arena.allocator(), again, .{}));

    // An open tree is listed as a closed one is.
    const still = try result(try operator.call("tree.list", Empty{}));

    try testing.expectEqualStrings(scene.tree, (try get((try get(still, &.{"trees"})).array.items[0], &.{"tree"})).string);
}

test "a definition outlives the runtime layer, and its versions are told to the operators" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var card: Reference = undefined;

    {
        var bench: Bench = .init(.{ .storage = try files(tmp) });
        defer bench.deinit();

        var operator: Client = try .open(&bench, .operator);

        const scene = try Scene.set(&operator);

        var other: Client = try .open(&bench, .operator);
        var ann: Client = try .open(&bench, .{ .participant = try .fromText(scene.ann) });

        card = try kept(arena.allocator(), try Reference.put(&operator, .{
            .card = .{ .description = "Высокая.", .greetings = .{.{ .text = "Hello." }} },
        }));

        const told = try other.lines();

        try testing.expectEqual(1, told.len);
        try testing.expectEqualStrings("definition.added", (try get(told[0], &.{"method"})).string);
        try testing.expectEqualStrings(card.version, (try get(told[0], &.{ "params", "data", "version", "id" })).string);
        try testing.expectEqual(0, (try ann.lines()).len);
    }

    var bench: Bench = .init(.{ .storage = try files(tmp) });
    defer bench.deinit();

    var operator: Client = try .open(&bench, .operator);

    const whole = .{ .definition = card.definition };
    const listed = try result(try operator.call("definition.list", Empty{}));

    try testing.expectEqualStrings(card.definition, (try get((try get(listed, &.{"definitions"})).array.items[0], &.{"definition"})).string);

    const read = try result(try operator.call("definition.read", whole));
    const body = try get(read, &.{ "version", "body" });

    try testing.expectEqualStrings("Высокая.", (try get(body, &.{ "card", "description" })).string);

    // What was read is what a client puts again, ids and unset members
    // and all.
    const edit = .{ .definition = card.definition, .expect = card.version, .name = "Two", .body = body };
    const second = try result(try operator.call("definition.put", edit));
    const late = try response(try operator.call("definition.put", edit));

    try testing.expectEqualStrings("conflict", (try get(late, &.{ "error", "data", "code" })).string);
    try testing.expectEqualStrings((try get(second, &.{"version"})).string, (try get(late, &.{ "error", "data", "version" })).string);

    const again = try result(try operator.call("definition.read", whole));

    try testing.expectEqualStrings(
        (try get((try get(body, &.{ "card", "greetings" })).array.items[0], &.{"id"})).string,
        (try get((try get(again, &.{ "version", "body", "card", "greetings" })).array.items[0], &.{"id"})).string,
    );

    _ = try result(try operator.call("definition.delete", whole));

    try testing.expectEqualStrings("not_found", try code(try operator.call("definition.read", whole)));
    try testing.expectEqualStrings("not_found", try code(try operator.call("definition.delete", whole)));
}

test "a chat outlives the runtime layer with what it is bound to, and says which version it lacks" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();

    var references: [3]Reference = undefined;
    var scene: Scene = undefined;
    var chats: []const u8 = undefined;

    {
        var bench: Bench = .init(.{ .storage = try files(tmp) });
        defer bench.deinit();

        var operator: Client = try .open(&bench, .operator);

        scene = try kept(arena, try Scene.set(&operator));

        inline for (.{ .{ .card = Empty{} }, .{ .persona = Empty{} }, .{ .lorebook = Empty{} } }, &references) |body, *reference| {
            reference.* = try kept(arena, try Reference.put(&operator, body));
        }

        _ = try result(try scene.bind(&operator, scene.bo, Scene.bound, .{ .character = .{ .card = references[0], .budget = roomy } }));

        const read = try result(try operator.call("tree.read", .{ .tree = scene.tree }));

        chats = try std.json.Stringify.valueAlloc(arena, try get(read, &.{"chats"}), .{});
    }

    _, const persona, const lorebook = references;

    const script = [_]transport.Answer{&.{ delta(0, .open, "Good morning."), end }};

    var bench: Bench = .init(.{ .storage = try files(tmp), .script = &script });
    defer bench.deinit();

    var operator: Client = try .open(&bench, .operator);

    _ = try result(try operator.call("tree.open", .{ .tree = scene.tree }));

    const read = try result(try operator.call("tree.read", .{ .tree = scene.tree }));

    try testing.expectEqualStrings(chats, try std.json.Stringify.valueAlloc(arena, try get(read, &.{"chats"}), .{}));

    // Two definitions that the state does not know, in one command.
    const bound = try scene.bind(&operator, scene.ann, null, .{ .human = .{ .persona = persona, .lorebooks = .{lorebook} } });
    const seq = (try get(bound[0], &.{ "params", "seq" })).integer;

    _ = try result(bound);

    _, const done = try scene.generate(&operator, scene.root);
    const head = try idOf((try events(arena, done, .@"node.added"))[0]);

    // The storage has one that it cannot read, and then none.
    const definitions = bench.runtime.ports.storage.files.dirs.get(.definitions);
    const file = try std.mem.concat(arena, u8, &.{ persona.definition, ".jsonl" });

    try definitions.writeFile(testing.io, .{ .sub_path = file, .data = "nonsense\n" });
    bench.runtime.kernel.forget(try .fromText(persona.definition));

    try expectLacks(persona.version, "damaged", try scene.start(&operator, head));

    try definitions.deleteFile(testing.io, file);

    try expectLacks(persona.version, "unbound", try scene.start(&operator, head));
    try expectLacks(persona.version, "not_found", try scene.bind(&operator, scene.ann, seq, .{ .human = .{ .persona = persona } }));
}

test "a tree that cannot be opened is refused by the reason" {
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var bench: Bench = .init(.{ .storage = try files(tmp) });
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

    var bench: Bench = .init(.{ .storage = try files(tmp) });
    defer bench.deinit();

    var operator: Client = try .open(&bench, .operator);

    const scene = try Scene.set(&operator);
    const open = .{ .tree = scene.tree };

    const trees = bench.runtime.ports.storage.files.dirs.get(.trees);
    const name = try std.mem.concat(bench.arena.allocator(), u8, &.{ scene.tree, ".jsonl" });

    try trees.setFilePermissions(io, name, .fromMode(0o000), .{});

    for ([_][]const u8{ "failed", "not_found" }) |expected| {
        try testing.expectEqualStrings(expected, try code(try scene.say(&operator, scene.root, scene.ann, "Hello.")));
    }

    try testing.expectEqualStrings("failed", try code(try operator.call("tree.open", open)));

    try trees.setFilePermissions(io, name, .fromMode(0o600), .{});

    _ = try result(try operator.call("tree.open", open));
    _ = try result(try scene.say(&operator, scene.root, scene.ann, "Hello."));
}

test "a message has the name on a card, which is kept in memory until it is removed" {
    var bench: Bench = .init(.{});
    defer bench.deinit();

    var operator: Client = try .open(&bench, .operator);

    const scene = try Scene.set(&operator);
    const card: Reference = try .put(&operator, .{ .card = .{ .nickname = "Bobby" } });
    const bodies = &bench.runtime.shelf.bodies;

    _ = try result(try scene.bind(&operator, scene.bo, Scene.bound, .{ .character = .{ .card = card, .budget = roomy } }));

    try testing.expectEqualStrings("Hello, Bobby.", try textOf(try scene.greet(&operator, "Hello, {{char}}.")));
    try testing.expectEqual(1, bodies.count());

    _ = try result(try operator.call("definition.delete", .{ .definition = card.definition }));

    try testing.expectEqual(0, bodies.count());
}

test "the definitions of a chat reach the provider, and are read from the storage once" {
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const script = [_]transport.Answer{ &.{.{ .chunk = spoken("end_turn") }}, &.{.{ .chunk = spoken("end_turn") }} };

    var bench: Bench = .init(.{ .storage = try files(tmp), .script = &script, .provider = messages });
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
    _ = try result(try scene.bind(&operator, scene.bo, Scene.bound, .{ .character = .{ .card = card, .prompt = prompt, .parameters = parameters, .budget = roomy } }));

    var head = scene.root;

    for ([_]struct { []const u8, []const u8 }{ .{ scene.bo, "{{char}} nods at {{user}}." }, .{ scene.ann, "Hello, {{char}}." } }) |said| {
        const author, const text = said;
        const appended = try result(try scene.say(&operator, head, author, text));

        head = (try get(appended, &.{"node"})).string;
    }

    _, const seen = try scene.generate(&operator, head);

    head = try idOf((try events(arena, seen, .@"node.added"))[0]);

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

    head = try idOf((try events(arena, again, .@"node.added"))[0]);

    try expectLacks(card.version, "damaged", try scene.start(&operator, head));
}

test "a generation whose definitions take more memory than the host gives them is refused as full" {
    var bench: Bench = .init(.{ .options = .{ .bodies_len = 1 } });
    defer bench.deinit();

    var operator: Client = try .open(&bench, .operator);

    const scene = try Scene.set(&operator);
    const card: Reference = try .put(&operator, .{ .card = .{ .nickname = "Bobby" } });

    _ = try result(try scene.bind(&operator, scene.bo, Scene.bound, .{ .character = .{ .card = card, .budget = roomy } }));

    try expectLacks(card.version, "full", try scene.start(&operator, scene.root));

    // A message that names Bo is not refused for that.
    try testing.expectEqualStrings("Hello, Bo.", try textOf(try scene.greet(&operator, "Hello, {{char}}.")));
}
