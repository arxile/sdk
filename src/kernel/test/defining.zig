// SPDX-License-Identifier: MPL-2.0

//! The definitions as a client changes them: their versions, the ids of
//! their elements, and what of a body is refused.

const std = @import("std");
const protocol = @import("protocol");

const kernel_zig = @import("../kernel.zig");
const scenes = @import("scenes.zig");

const Bench = scenes.Bench;
const Body = protocol.definition.Body;
const Command = protocol.command.Command;
const DefinitionId = protocol.id.DefinitionId;
const ElementId = protocol.id.ElementId;
const Reply = protocol.command.Reply;
const Scene = scenes.Scene;
const VersionId = protocol.id.VersionId;
const ann_side = scenes.ann_side;
const definition = protocol.definition;
const operator = scenes.operator;
const testing = std.testing;

fn newPersona(description: []const u8) Command {
    return .{ .@"definition.put" = .{ .name = "Ann", .body = .{ .persona = .{ .description = description } } } };
}

fn put(bench: *Bench, command: Command) !Reply.DefinitionPut {
    return (try bench.reply(operator, command)).@"definition.put";
}

test "a definition gets versions, and an author who saw an older one is refused" {
    var bench: Bench = .init();
    defer bench.deinit();

    _ = try Scene.set(&bench);

    const sent = try bench.send(operator, newPersona("Tall."));
    const first = sent.answer.?.reply.@"definition.put";
    const added = sent.change.?.added;

    try testing.expect(added.first);
    try testing.expectEqual(first.definition, added.definition);
    try testing.expectEqual(first.version, added.version.id);
    try testing.expectEqual(null, added.version.parent);
    try testing.expectEqualStrings("Tall.", added.version.body.persona.description.?);
    try testing.expectEqual(0, sent.records.len);

    // The operator hears of it, and neither participant does.
    try testing.expectEqual(1, sent.announcements.len);
    try testing.expectEqual(operator, sent.announcements[0].connection);
    try testing.expectEqual(.persona, sent.announcements[0].notice.@"definition.added".kind);
    try testing.expectEqual(first.version, sent.announcements[0].notice.@"definition.added".version.id);

    var edit = newPersona("Very tall.").@"definition.put";

    edit.definition = first.definition;
    edit.expect = first.version;

    const again = try bench.send(operator, .{ .@"definition.put" = edit });
    const second = again.answer.?.reply.@"definition.put";

    try testing.expect(!again.change.?.added.first);
    try testing.expectEqual(first.version, again.change.?.added.version.parent.?);

    // The same command once more, as after a lost result.
    const before = bench.kernel.fingerprint();
    const late = try bench.refusal(operator, .{ .@"definition.put" = edit });

    try testing.expectEqual(.conflict, late.code);
    try testing.expectEqual(second.version, late.version.?);
    try testing.expectEqual(null, late.head);
    try testing.expectEqual(before, bench.kernel.fingerprint());
}

test "an element without an id is given one, and one that has an id keeps it" {
    var bench: Bench = .init();
    defer bench.deinit();

    _ = try Scene.set(&bench);

    const own: ElementId = .{ .bytes = @splat(0x77) };

    const sent = try bench.send(operator, .{ .@"definition.put" = .{ .name = "Bo", .body = .{ .card = .{
        .greetings = &.{ .{ .text = "Hello." }, .{ .id = own, .text = "Hi." }, .{ .text = "Hey." } },
        .lorebook = .{ .entries = &.{
            .{ .content = "It rains.", .keys = &.{.{ .plain = "rain" }}, .filters = &.{.{ .said = .none, .keys = &.{.{ .plain = "sun" }} }} },
            .{ .content = "It snows.", .greeting = own },
        } },
    } } } });

    const card = sent.change.?.added.version.body.card;
    const entries = card.lorebook.?.entries;

    try testing.expectEqual(own, card.greetings[1].id.?);
    try testing.expect(!card.greetings[0].id.?.eql(card.greetings[2].id.?));
    try testing.expect(!entries[0].id.?.eql(entries[1].id.?));
    try testing.expect(entries[0].filters[0].id != null);
    try testing.expectEqualStrings("rain", entries[0].keys[0].plain);
}

test "a body that means nothing or passes a bound is refused and leaves the state as it was" {
    var bench: Bench = .init();
    defer bench.deinit();

    bench.kernel.limits.elements = 4;

    _ = try Scene.set(&bench);

    const own: ElementId = .{ .bytes = @splat(0x77) };
    const Entry = definition.Lorebook.Entry;

    const inBook = struct {
        fn inBook(comptime entry: Entry) Body {
            return .{ .lorebook = .{ .entries = &.{entry} } };
        }
    }.inBook;

    const bodies = [_]Body{
        .{ .persona = .{ .description = "\xff" } },
        .{ .persona = .{ .assets = &.{.{ .kind = "", .name = "main", .source = .{ .address = "a" } }} } },
        .{ .card = .{ .greetings = &.{ .{ .id = own, .text = "a" }, .{ .id = own, .text = "b" } } } },
        .{ .card = .{ .examples = &.{ .{ .text = "a" }, .{ .text = "a" }, .{ .text = "a" }, .{ .text = "a" }, .{ .text = "a" } } } },
        .{ .parameters = .{ .stop = &.{""} } },
        inBook(.{ .content = "a", .keys = &.{.{ .plain = "" }} }),
        inBook(.{ .content = "a", .keys = &.{.{ .pattern = .{ .text = "" } }} }),
        inBook(.{ .content = "a", .filters = &.{.{ .said = .all, .keys = &.{.{ .plain = "" }} }} }),
        inBook(.{ .content = "a", .chance = 101 }),
        inBook(.{ .content = "a", .every = .{ .of = .replies, .number = 0 } }),
        inBook(.{ .content = "a", .group = .{ .name = "" } }),
        // The greeting of no card.
        inBook(.{ .content = "a", .greeting = own }),
        .{ .card = .{ .greetings = &.{.{ .text = "a" }}, .lorebook = .{ .entries = &.{.{ .content = "a", .greeting = own }} } } },
    };

    const before = bench.kernel.fingerprint();

    for (bodies, 0..) |body, index| {
        errdefer std.debug.print("case {d}\n", .{index});

        const refused = try bench.send(operator, .{ .@"definition.put" = .{ .name = "x", .body = body } });

        try testing.expectEqual(.invalid_params, refused.answer.?.refused.code);
        try testing.expectEqual(null, refused.change);
        try testing.expectEqual(0, refused.announcements.len);
        try testing.expectEqual(before, bench.kernel.fingerprint());
    }

    // At the bound a body is taken.
    _ = try put(&bench, .{ .@"definition.put" = .{ .name = "x", .body = .{ .card = .{
        .examples = &.{ .{ .text = "a" }, .{ .text = "a" }, .{ .text = "a" }, .{ .text = "a" } },
    } } } });
}

test "a version is bounded by what it takes when it is written" {
    var bench: Bench = .init();
    defer bench.deinit();

    _ = try Scene.set(&bench);

    // What an entry leaves unset is written as well, so a short command
    // makes a long version.
    const sparse: Command = .{ .@"definition.put" = .{ .name = "x", .body = .{ .lorebook = .{ .entries = &.{.{ .content = "" }} } } } };

    const taken = try bench.send(operator, sparse);
    const len = protocol.wire.lengthOf(taken.change.?.added.version);

    try testing.expect(len > 512);

    bench.kernel.limits.definition_len = @intCast(len - 1);

    const before = bench.kernel.fingerprint();
    const refused = try bench.send(operator, sparse);

    try testing.expectEqual(.invalid_params, refused.answer.?.refused.code);
    try testing.expectEqual(null, refused.change);
    try testing.expectEqual(before, bench.kernel.fingerprint());

    bench.kernel.limits.definition_len = @intCast(len);

    _ = try put(&bench, sparse);
}

test "a version is of the kind of its definition, and names what it follows" {
    var bench: Bench = .init();
    defer bench.deinit();

    bench.kernel.limits.versions = 2;

    _ = try Scene.set(&bench);

    const first = try put(&bench, newPersona("Tall."));
    const second = try put(&bench, .{ .@"definition.put" = .{
        .definition = first.definition,
        .expect = first.version,
        .name = "Ann",
        .body = .{ .persona = .{} },
    } });

    const base: Command.DefinitionPut = .{
        .definition = first.definition,
        .expect = second.version,
        .name = "Ann",
        .body = .{ .persona = .{} },
    };

    var card = base;
    var blind = base;
    var nameless = base;
    var orphan = base;

    card.body = .{ .card = .{} };
    blind.expect = null;
    nameless.name = "";
    orphan.definition = null;

    const cases = [_]struct { Command.DefinitionPut, protocol.failure.Code }{
        .{ card, .invalid_params },
        .{ blind, .invalid_params },
        .{ nameless, .invalid_params },
        .{ orphan, .invalid_params },
        .{ base, .full },
    };

    for (cases) |case| {
        const params, const code = case;

        try testing.expectEqual(code, (try bench.refusal(operator, .{ .@"definition.put" = params })).code);
    }
}

test "a version is removed, and the definition goes with its last one" {
    var bench: Bench = .init();
    defer bench.deinit();

    _ = try Scene.set(&bench);

    const first = try put(&bench, newPersona("Tall."));
    const second = try put(&bench, .{ .@"definition.put" = .{
        .definition = first.definition,
        .expect = first.version,
        .name = "Ann",
        .body = .{ .persona = .{} },
    } });

    const remove = struct {
        fn remove(id: DefinitionId, version: ?VersionId) Command {
            return .{ .@"definition.delete" = .{ .definition = id, .version = version } };
        }
    }.remove;

    const older = try bench.send(operator, remove(first.definition, first.version));

    try testing.expectEqual(first.version, older.change.?.removed.version.?);
    try testing.expectEqual(first.version, older.announcements[0].notice.@"definition.deleted".version.?);
    try testing.expectEqual(.not_found, (try bench.refusal(operator, remove(first.definition, first.version))).code);

    const last = try bench.send(operator, remove(first.definition, second.version));

    try testing.expectEqual(null, last.change.?.removed.version);
    try testing.expectEqual(0, bench.kernel.definitions.count());

    // One with several versions goes whole as well.
    const other = try put(&bench, newPersona("Small."));

    _ = try put(&bench, .{ .@"definition.put" = .{
        .definition = other.definition,
        .expect = other.version,
        .name = "Ann",
        .body = .{ .persona = .{} },
    } });

    const whole = try bench.send(operator, remove(other.definition, null));

    try testing.expectEqual(null, whole.change.?.removed.version);
    try testing.expectEqual(0, bench.kernel.definitions.count());
}

test "what the state does not know of a definition is asked for, on the word of an operator" {
    var bench: Bench = .init();
    defer bench.deinit();

    _ = try Scene.set(&bench);

    const id: DefinitionId = .{ .bytes = @splat(0x10) };
    const latest: VersionId = .{ .bytes = @splat(0x12) };

    const edit: Command = .{ .@"definition.put" = .{
        .definition = id,
        .expect = latest,
        .name = "Ann",
        .body = .{ .persona = .{} },
    } };

    const read: Command = .{ .@"definition.read" = .{ .definition = id } };
    const drop: Command = .{ .@"definition.delete" = .{ .definition = id } };

    for ([_]Command{ edit, drop }) |command| {
        const asked = try bench.send(operator, command);

        try testing.expectEqual(id, asked.answer.?.lookup.versions);
        try testing.expectEqual(null, asked.change);
    }

    try testing.expectEqual(.definitions, (try bench.send(operator, .{ .@"definition.list" = .{} })).answer.?.lookup);
    try testing.expectEqual(id, (try bench.send(operator, read)).answer.?.lookup.definition.definition);

    for ([_]Command{ edit, drop, read, .{ .@"definition.list" = .{} } }) |command| {
        try testing.expectEqual(.forbidden, (try bench.refusal(ann_side, command)).code);
    }

    // Told which there are, the kernel takes the same command.
    try bench.kernel.know(id, .persona, &.{
        .{ .id = .{ .bytes = @splat(0x11) }, .parent = null, .created = 1, .name = "Ann" },
        .{ .id = latest, .parent = null, .created = 2, .name = "Ann" },
    });

    const taken = try bench.send(operator, edit);

    try testing.expectEqual(id, taken.answer.?.reply.@"definition.put".definition);
    try testing.expect(!taken.change.?.added.first);

    bench.kernel.forget(id);
    bench.kernel.forget(id);

    try testing.expectEqual(0, bench.kernel.definitions.count());
}
