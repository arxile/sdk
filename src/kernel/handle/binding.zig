// SPDX-License-Identifier: MPL-2.0

//! The command that binds a participant of a chat, and what a generation
//! takes from the bindings.

const std = @import("std");
const protocol = @import("protocol");

const kernel_zig = @import("../kernel.zig");
const step_zig = @import("../step.zig");
const tree_zig = @import("../state/tree.zig");

const Allocator = std.mem.Allocator;
const Command = protocol.command.Command;
const HandleError = step_zig.HandleError;
const Input = kernel_zig.Input;
const Kind = protocol.definition.Kind;
const Limits = kernel_zig.Limits;
const Nickname = @import("../context/names.zig").Nickname;
const ParticipantId = protocol.id.ParticipantId;
const Reply = protocol.command.Reply;
const Role = protocol.model.Role;
const Sources = @import("../context/prompt.zig").Sources;
const Step = step_zig.Step;
const Tree = tree_zig.Tree;
const model = protocol.model;

pub fn bind(step: *Step, role: Role, params: Command.ChatBind) HandleError!Reply.Empty {
    const gpa = step.kernel.gpa;
    const located = try step.locate(role, params.chat);
    const tree = located.tree;
    const chat = located.chat;
    const participant = tree.participants.get(params.participant) orelse return error.NotFound;

    if (!try tree_zig.soundBinding(step.arena, participant.kind, params.binding)) return error.InvalidParams;
    if (chat.state != .idle) return error.Busy;

    // What tells of the binding that is replaced, and what goes with it.
    const seq: ?u64, const freed: usize = if (chat.bindings.get(params.participant)) |held|
        .{ held.value.seq, tree_zig.references(held.value.binding) }
    else
        .{ null, 0 };

    if (seq != params.expect) {
        step.refused.seq = seq;

        return error.Conflict;
    }

    const wanted = tree_zig.references(params.binding);

    var held_now: usize = 0;

    for (chat.bindings.values()) |held| held_now += tree_zig.references(held.value.binding);

    // A tree of a host with more room may hold more than this one allows,
    // and is only kept from growing.
    if (wanted > freed and held_now - freed + wanted > step.kernel.limits.references) return error.Full;

    for (try names(step.arena, params.binding)) |name| try expectKept(step, name, error.NotFound);

    try chat.bindings.ensureUnusedCapacity(gpa, 1);

    const held = try tree_zig.own(gpa, model.Bound, .{
        .participant = params.participant,
        .seq = step.next(tree),
        .binding = params.binding,
    });
    errdefer gpa.free(held.block);

    try step.emit(tree, .@"chat.bound", .{
        .chat = params.chat,
        .participant = params.participant,
        .binding = params.binding,
    });

    chat.bind(gpa, held);
    step.commit(tree);

    return .{};
}

/// The bindings that a generation of `speaker` is made with: its own, and
/// those of the humans, which every character may know. The list lives in
/// `arena`, and what it points to in the state.
pub fn taken(arena: Allocator, chat: *const Tree.Chat, speaker: ParticipantId) Allocator.Error![]const model.Bound {
    var list: std.ArrayList(model.Bound) = .empty;

    for (chat.bindings.values()) |held| {
        const bound = held.value;

        if (bound.binding == .human or bound.participant.eql(speaker)) try list.append(arena, bound);
    }

    return list.items;
}

/// What a generation is made with.
pub const Equipment = struct {
    budget: model.Budget,
    sources: Sources,
};

/// Finds what a generation of `speaker` is made with, which is a character,
/// and refuses one that cannot have all its bindings name. The lorebooks
/// are looked for and not read, since a request takes nothing from them.
pub fn equip(step: *Step, located: step_zig.Located, speaker: ParticipantId) HandleError!Equipment {
    const own = located.chat.bindings.get(speaker) orelse return error.Unbound;

    var asked: std.MultiArrayList(struct { kind: Kind, reference: model.Reference, user: []const u8 }) = .empty;

    for (try taken(step.arena, located.chat, speaker)) |bound| {
        const user = located.tree.participants.get(bound.participant).?.name;

        for (try names(step.arena, bound.binding)) |name| {
            try expectKept(step, name, error.Unbound);

            if (name.kind != .lorebook) try asked.append(step.arena, .{ .kind = name.kind, .reference = name.reference, .user = user });
        }
    }

    const references = asked.items(.reference);

    var sources: Sources = .{};
    var personas: std.ArrayList(Sources.Persona) = .empty;

    for (asked.items(.kind), references, asked.items(.user), try step.bodiesOf(references)) |kind, reference, user, found| {
        const body = try expectBody(step, .{ .kind = kind, .reference = reference }, found);
        const definition = reference.definition;

        switch (kind) {
            .card => sources.card = .{ .definition = definition, .body = &body.card },
            .lorebook => unreachable,
            .parameters => sources.parameters = .{ .definition = definition, .body = &body.parameters },
            .persona => try personas.append(step.arena, .{ .definition = definition, .user = user, .body = &body.persona }),
            .prompt => sources.prompt = .{ .definition = definition, .body = &body.prompt },
        }
    }

    sources.personas = personas.items;

    return .{ .budget = own.value.binding.character.budget, .sources = sources };
}

/// Refuses a generation that cannot have what a version holds: by the word
/// of the storage, or as unbound where the version is gone or of another
/// kind by now.
fn expectBody(step: *Step, name: Name, found: Input.Read.Found) HandleError!*const protocol.definition.Body {
    switch (found) {
        .body => |body| if (body.* == name.kind) return body,
        .lost => |code| if (code != .not_found) {
            step.refused = .{ .code = code, .needs = name.reference };

            return error.Refused;
        },
    }

    step.refused.needs = name.reference;

    return error.Unbound;
}

/// What the characters of a chat are called by their cards. One without a
/// nickname is left out, and so is one whose card cannot be had: a message
/// that names it is not refused for that.
pub fn nicknames(step: *Step, chat: *const Tree.Chat) HandleError![]const Nickname {
    var cards: std.MultiArrayList(struct { participant: ParticipantId, reference: model.Reference }) = .empty;

    for (chat.bindings.values()) |held| switch (held.value.binding) {
        .human => {},
        .character => |character| if (character.card) |card| {
            try cards.append(step.arena, .{ .participant = held.value.participant, .reference = card });
        },
    };

    var list: std.ArrayList(Nickname) = .empty;

    for (cards.items(.participant), try step.bodiesOf(cards.items(.reference))) |participant, found| {
        const body = switch (found) {
            .body => |body| body,
            .lost => continue,
        };

        if (body.* != .card) continue;

        if (nicknameOf(step.kernel.limits, body.card)) |name| try list.append(step.arena, .{ .participant = participant, .name = name });
    }

    return list.items;
}

/// Null for a card without a nickname, and for one that is blank or longer
/// than a name may be: it is said once for each character that has it.
pub fn nicknameOf(limits: Limits, card: protocol.definition.Card) ?[]const u8 {
    const nickname = card.nickname orelse return null;

    return if (nickname.len > limits.name_len or model.blank(nickname)) null else nickname;
}

/// A version that a binding names, and the kind that its definition has to
/// be of.
const Name = struct {
    kind: Kind,
    reference: model.Reference,
};

/// Every version that `binding` names. A member that holds one is called
/// for its kind, so a kind that a binding gains is found here by itself.
fn names(arena: Allocator, binding: model.Binding) Allocator.Error![]const Name {
    var list: std.ArrayList(Name) = try .initCapacity(arena, tree_zig.references(binding));

    switch (binding) {
        inline else => |members| {
            const info = @typeInfo(@TypeOf(members)).@"struct";

            inline for (info.field_names, info.field_types) |member, Member| {
                if (Member != ?model.Reference) continue;

                if (@field(members, member)) |reference| {
                    list.appendAssumeCapacity(.{ .kind = @field(Kind, member), .reference = reference });
                }
            }

            for (members.lorebooks) |reference| list.appendAssumeCapacity(.{ .kind = .lorebook, .reference = reference });
        },
    }

    std.debug.assert(list.items.len == list.capacity);

    return list.items;
}

/// Refuses with `refusal` a version that cannot be had.
fn expectKept(step: *Step, name: Name, refusal: step_zig.Refusal) HandleError!void {
    const reference = name.reference;

    const definition = try step.definitionOf(reference.definition, .{
        .code = step_zig.code(refusal),
        .needs = reference,
    });

    const fits = definition.kind == name.kind;

    if (fits and definition.versions.contains(reference.version)) return;

    // Whoever binds a book in the place of a card made a mistake. A
    // generation did not choose what it is bound to, and lacks a card.
    if (!fits and refusal == error.NotFound) return error.InvalidParams;

    step.refused.needs = reference;

    return refusal;
}
