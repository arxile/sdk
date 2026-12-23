// SPDX-License-Identifier: MPL-2.0

//! The kernel driven as the runtime layer drives it, with a clock and an
//! entropy that the test fixes, and the scene that most tests set on it.

const std = @import("std");
const effects = @import("effects");
const protocol = @import("protocol");

const kernel_zig = @import("../kernel.zig");

const Command = protocol.command.Command;
const ConnectionId = kernel_zig.ConnectionId;
const Failure = protocol.failure.Failure;
const GenerationId = protocol.id.GenerationId;
const Input = kernel_zig.Input;
const NodeId = protocol.id.NodeId;
const Output = kernel_zig.Output;
const ParticipantId = protocol.id.ParticipantId;
const Reply = protocol.command.Reply;
const definition = protocol.definition;
const event = protocol.event;
const model = protocol.model;
const testing = std.testing;

pub const operator: ConnectionId = @fromBackingInt(1);
pub const ann_side: ConnectionId = @fromBackingInt(2);
pub const cy_side: ConnectionId = @fromBackingInt(3);

/// A token to a byte of text, so that a test reads a cost off the length of
/// what was said. The kernel may not import the extensions, so its tests
/// bring a measure of their own.
fn byByte(speaker: ParticipantId, turn: effects.Request.Turn) effects.format.Cost {
    _ = speaker;

    var tokens: u32 = 0;

    for (turn.parts) |part| tokens += @intCast(part.content.text.len);

    return .{ .tokens = tokens, .exact = false };
}

fn textByByte(text: []const u8) effects.format.Cost {
    return .{ .tokens = @intCast(text.len), .exact = false };
}

fn addsNothing(phrases: effects.Phrases) effects.format.Cost {
    _ = phrases;

    return .nothing;
}

/// What carries the calls of every test that does not say otherwise.
pub const carrier: Input.Carrier = .{
    .named = .{ .format = "bytes", .model = "a-model" },
    .measure = .{ .turn = byByte, .text = textByByte, .added = addsNothing },
};

/// When the tests begin, in milliseconds since the Unix epoch: at 22:13 in
/// UTC, which the offset of a bench makes 00:13.
pub const began: i64 = 1_700_000_000_000;

/// A budget that no test here fills.
pub const roomy: model.Budget = .{ .window = 1 << 20, .reserve = 1 << 10 };

/// A definition of each kind, by the version that the tests bind to.
pub const book: model.Reference = named(0x01);
pub const card: model.Reference = named(0x02);
pub const persona: model.Reference = named(0x03);
pub const prompt: model.Reference = named(0x04);
pub const parameters: model.Reference = named(0x05);

fn named(comptime byte: u8) model.Reference {
    return .{ .definition = .{ .bytes = @splat(byte) }, .version = .{ .bytes = @splat(0x10 + byte) } };
}

/// The binding of a character that has `reference` for its card.
pub fn playing(reference: model.Reference) model.Binding {
    return .{ .character = .{ .card = reference, .budget = roomy } };
}

pub const Bench = struct {
    kernel: kernel_zig.Kernel,
    arena: std.heap.ArenaAllocator,
    /// Holds the lists of `stored`. What the records point to lies in
    /// their trees.
    shelf: std.heap.ArenaAllocator,
    /// The records of each step that had some, as a storage keeps them.
    stored: std.ArrayList([]const event.Event) = .empty,
    /// What the versions hold, which the kernel asks for.
    bodies: std.array_hash_map.Auto(protocol.id.VersionId, *const definition.Body) = .empty,
    carrier: Input.Carrier = carrier,
    now: i64 = began,
    offset: i32 = 120,
    tick: u8 = 0,
    /// While set, the time and the entropy stand still, as they would if
    /// the runtime layer repeated them.
    frozen: bool = false,

    /// The version that `define` puts after the one it is given.
    pub const later: protocol.id.VersionId = .{ .bytes = @splat(0xaa) };

    pub fn init() Bench {
        return .initWith(.{});
    }

    pub fn initWith(limits: kernel_zig.Limits) Bench {
        return .{
            .kernel = .init(testing.allocator, limits),
            .arena = .init(testing.allocator),
            .shelf = .init(testing.allocator),
        };
    }

    pub fn deinit(bench: *Bench) void {
        bench.kernel.deinit();
        bench.shelf.deinit();
        bench.arena.deinit();
    }

    /// The output holds until the next call, which reuses the arena.
    pub fn feed(bench: *Bench, what: Input.What) !Output {
        _ = bench.arena.reset(.retain_capacity);

        if (!bench.frozen) {
            bench.now += 1;
            bench.tick +%= 1;
        }

        const output = try bench.kernel.step(bench.arena.allocator(), .{
            .now = bench.now,
            .offset = bench.offset,
            .entropy = @splat(bench.tick),
            .carrier = bench.carrier,
            .what = what,
        });

        const shelf = bench.shelf.allocator();

        if (output.records.len != 0) try bench.stored.append(shelf, try shelf.dupe(event.Event, output.records));

        return output;
    }

    /// Gives the kernel a command, and once more with the bodies when it
    /// asks for some.
    pub fn send(bench: *Bench, connection: ConnectionId, command: Command) !Output {
        const output = try bench.feed(.{ .command = .{ .connection = connection, .command = command } });

        const asked = switch (output.answer.?) {
            .unread => |references| references,
            else => return output,
        };

        const read = try bench.shelf.allocator().alloc(Input.Read, asked.len);

        for (asked, read) |reference, *one| one.* = .{
            .reference = reference,
            .found = if (bench.bodies.get(reference.version)) |body| .{ .body = body } else .{ .lost = .not_found },
        };

        return bench.feed(.{ .command = .{ .connection = connection, .command = command, .read = read } });
    }

    /// Keeps what a version holds. `body` outlives the bench.
    pub fn shelve(bench: *Bench, version: protocol.id.VersionId, body: *const definition.Body) !void {
        try bench.bodies.put(bench.shelf.allocator(), version, body);
    }

    /// Tells the kernel of a definition whose versions are the one that
    /// `reference` names, which holds `body`, and one after it. `body`
    /// outlives the bench.
    pub fn define(bench: *Bench, reference: model.Reference, body: *const definition.Body) !void {
        try bench.shelve(reference.version, body);

        try bench.kernel.know(reference.definition, body.*, &.{
            .{ .id = reference.version, .parent = null, .created = 1, .name = "one" },
            .{ .id = later, .parent = reference.version, .created = 2, .name = "two" },
        });
    }

    /// As `define`, for a version that says nothing.
    pub fn know(bench: *Bench, kind: definition.Kind, reference: model.Reference) !void {
        try bench.define(reference, switch (kind) {
            inline else => |known| &@unionInit(definition.Body, @tagName(known), .{}),
        });
    }

    pub fn reply(bench: *Bench, connection: ConnectionId, command: Command) !Reply {
        const output = try bench.send(connection, command);

        return switch (output.answer.?) {
            .reply => |accepted| accepted,
            .refused, .lookup, .unknown, .unread => error.TestUnexpectedResult,
        };
    }

    /// Why a command is refused, which leaves the state as it was and tells
    /// nobody of anything.
    pub fn refusal(bench: *Bench, connection: ConnectionId, command: Command) !Failure {
        const before = bench.kernel.fingerprint();
        const output = try bench.send(connection, command);

        const refused = switch (output.answer.?) {
            .reply, .lookup, .unknown, .unread => return error.TestUnexpectedResult,
            .refused => |refused| refused,
        };

        try testing.expectEqualDeep(Output{ .answer = output.answer }, output);
        try testing.expectEqual(before, bench.kernel.fingerprint());

        return refused;
    }

    pub fn connect(bench: *Bench, connection: ConnectionId, role: model.Role) !void {
        _ = try bench.feed(.{ .opened = .{ .connection = connection, .role = role } });
        _ = try bench.reply(connection, .{ .hello = .{ .versions = &.{protocol.version} } });
    }

    pub fn report(bench: *Bench, generation: GenerationId, item: effects.Item) !Output {
        return bench.feed(.{ .effect = .{ .generation = generation, .item = item } });
    }

    pub fn head(bench: *Bench, scene: Scene) !NodeId {
        const read = try bench.reply(operator, .{ .@"tree.read" = .{ .tree = scene.tree } });

        return read.@"tree.read".chats[0].head;
    }
};

/// A tree with a human, Ann, and two characters, Bo and Cy, each bound to
/// the roomy budget; an operator; and a connection for Ann and for Cy.
pub const Scene = struct {
    tree: protocol.id.TreeId,
    root: NodeId,
    chat: protocol.id.ChatId,
    ann: ParticipantId,
    bo: ParticipantId,
    cy: ParticipantId,

    pub fn set(bench: *Bench) !Scene {
        try bench.connect(operator, .operator);

        const created = (try bench.reply(operator, .{ .@"tree.create" = .{
            .participants = &.{
                .{ .kind = .human, .name = "Ann" },
                .{ .kind = .character, .name = "Bo" },
                .{ .kind = .character, .name = "Cy" },
            },
            .chat = "main",
        } })).@"tree.create";

        const scene: Scene = .{
            .tree = created.tree,
            .root = created.root,
            .chat = created.chat,
            .ann = created.participants[0],
            .bo = created.participants[1],
            .cy = created.participants[2],
        };

        try bench.connect(ann_side, .{ .participant = scene.ann });
        try bench.connect(cy_side, .{ .participant = scene.cy });

        for ([_]ParticipantId{ scene.bo, scene.cy }) |character| {
            _ = try bench.reply(operator, scene.bind(character, null, .{ .character = .{ .budget = roomy } }));
        }

        return scene;
    }

    /// Binds `participant`, whose binding the change `expect` set.
    pub fn bind(scene: Scene, participant: ParticipantId, expect: ?u64, binding: model.Binding) Command {
        return .{ .@"chat.bind" = .{
            .chat = scene.chat,
            .participant = participant,
            .expect = expect,
            .binding = binding,
        } };
    }

    /// Binds `participant` in the place of the binding that it has.
    pub fn rebind(scene: Scene, bench: *Bench, participant: ParticipantId, binding: model.Binding) !void {
        const held = try scene.bound(bench, participant);

        _ = try bench.reply(operator, scene.bind(participant, held.seq, binding));
    }

    /// Binds Bo to all that a character may have but a lorebook, under
    /// `budget`, and Ann to a persona.
    pub fn equip(scene: Scene, bench: *Bench, budget: model.Budget) !void {
        try scene.rebind(bench, scene.bo, .{ .character = .{
            .card = card,
            .prompt = prompt,
            .parameters = parameters,
            .budget = budget,
        } });

        _ = try bench.reply(operator, scene.bind(scene.ann, null, .{ .human = .{ .persona = persona } }));
    }

    /// The binding that `participant` has in the chat.
    pub fn bound(scene: Scene, bench: *Bench, participant: ParticipantId) !model.Bound {
        const read = try bench.reply(operator, .{ .@"tree.read" = .{ .tree = scene.tree } });

        for (read.@"tree.read".chats[0].bindings.?) |held| {
            if (held.participant.eql(participant)) return held;
        }

        return error.TestUnexpectedResult;
    }

    /// Binds `character` to `budget` alone.
    pub fn allow(scene: Scene, bench: *Bench, character: ParticipantId, budget: model.Budget) !void {
        try scene.rebind(bench, character, .{ .character = .{ .budget = budget } });
    }

    /// The text is known at compile time, so that the part it makes lives
    /// in static memory and outlasts the call.
    pub fn say(scene: Scene, expect: NodeId, author: ParticipantId, comptime text: []const u8) Command {
        return .{ .@"node.append" = .{
            .chat = scene.chat,
            .expect = expect,
            .author = author,
            .parts = &.{.{ .visibility = .all, .content = .{ .text = text } }},
        } };
    }

    /// Bo thinks, and says something else, at the head.
    pub fn boGreets(scene: Scene, bench: *Bench) !NodeId {
        const greeted = try bench.reply(operator, .{ .@"node.append" = .{
            .chat = scene.chat,
            .expect = try bench.head(scene),
            .author = scene.bo,
            .parts = &.{
                .{ .visibility = .{ .only = &.{scene.bo} }, .content = .{ .text = "She is early." } },
                .{ .visibility = .all, .content = .{ .text = "Good morning." } },
            },
        } });

        return greeted.@"node.append".node;
    }

    /// Ann says `text` at the head.
    pub fn annSays(scene: Scene, bench: *Bench, comptime text: []const u8) !NodeId {
        const said = try bench.reply(ann_side, scene.say(try bench.head(scene), scene.ann, text));

        return said.@"node.append".node;
    }

    pub fn move(scene: Scene, bench: *Bench, to: NodeId) !void {
        _ = try bench.reply(operator, .{ .@"chat.move" = .{ .chat = scene.chat, .expect = try bench.head(scene), .to = to } });
    }

    pub fn start(scene: Scene, expect: NodeId, as: ParticipantId) Command {
        return .{ .@"generation.start" = .{ .chat = scene.chat, .expect = expect, .as = as } };
    }

    pub fn preview(scene: Scene, as: ParticipantId) Command {
        return .{ .@"generation.preview" = .{ .chat = scene.chat, .as = as } };
    }

    pub fn generate(scene: Scene, bench: *Bench, as: ParticipantId) !GenerationId {
        const started = try bench.reply(operator, scene.start(try bench.head(scene), as));

        return started.@"generation.start".generation;
    }

    /// Generates a reply at the head and finishes it, with a provider that
    /// says what it took for the request, once for each of `reports`,
    /// before its text.
    pub fn speak(scene: Scene, bench: *Bench, as: ParticipantId, comptime text: []const u8, reports: []const u64) !Answered {
        const started = try bench.send(operator, scene.start(try bench.head(scene), as));
        const generation = started.answer.?.reply.@"generation.start".generation;
        const transcript = started.effects[0].generate.transcript;

        // The transcript lies in the arena that the next step takes back;
        // the text of a part lies in the tree and stays.
        const turns = transcript.len;
        const opens = if (turns == 0) "" else transcript[0].parts[0].content.text;

        for (reports) |tokens| _ = try bench.report(generation, .{ .input = tokens });

        _ = try bench.report(generation, delta(0, .open, text));

        const done = try bench.report(generation, .finished);
        const node = (try first(done, operator, .@"node.added")).node;

        return .{ .turns = turns, .opens = opens, .node = node.id, .provenance = node.provenance.? };
    }
};

/// A finished generation: what its request held and what it added.
pub const Answered = struct {
    turns: usize,
    /// The text that opens the first turn; empty without a turn.
    opens: []const u8,
    node: NodeId,
    provenance: model.Provenance,
};

pub fn delta(part: u32, kind: enum { hidden, open }, text: []const u8) effects.Item {
    return .{ .delta = .{ .part = part, .hidden = kind == .hidden, .text = text } };
}

/// The events of one kind that `output` addresses to `connection`.
pub fn received(output: Output, connection: ConnectionId, name: event.Name) usize {
    var count: usize = 0;

    for (output.deliveries) |delivery| {
        if (delivery.connection == connection and delivery.event.body == name) count += 1;
    }

    return count;
}

/// The first of them.
pub fn first(output: Output, connection: ConnectionId, comptime name: event.Name) !@FieldType(event.Body, @tagName(name)) {
    for (output.deliveries) |delivery| {
        if (delivery.connection == connection and delivery.event.body == name) return @field(delivery.event.body, @tagName(name));
    }

    return error.TestExpectedEqual;
}
