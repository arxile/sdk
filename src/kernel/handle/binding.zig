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
const Kind = protocol.definition.Kind;
const Limits = kernel_zig.Limits;
const Nickname = @import("../context/names.zig").Nickname;
const ParticipantId = protocol.id.ParticipantId;
const Reply = protocol.command.Reply;
const Role = protocol.model.Role;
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

    const replaced: ?model.Bound = if (chat.bindings.get(params.participant)) |held| held.value else null;
    const seq: ?u64 = if (replaced) |bound| bound.seq else null;

    if (seq != params.expect) {
        step.refused.seq = seq;

        return error.Conflict;
    }

    const wanted = tree_zig.references(params.binding);
    const freed = if (replaced) |bound| tree_zig.references(bound.binding) else 0;

    var held_now: usize = 0;

    for (chat.bindings.values()) |held| held_now += tree_zig.references(held.value.binding);

    // A tree of a host with more room may hold more than this one allows,
    // and is only kept from growing.
    if (wanted > freed and held_now - freed + wanted > step.kernel.limits.references) return error.Full;

    for (try names(step.arena, params.binding)) |name| try expectKept(step, name, error.NotFound);

    try chat.bindings.ensureUnusedCapacity(gpa, 1);

    const held = try tree_zig.own(gpa, @as(model.Bound, .{
        .participant = params.participant,
        .seq = step.next(tree),
        .binding = params.binding,
    }));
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

/// Finds the budget of `speaker`, which is a character, and refuses a
/// generation that cannot have all its bindings name.
pub fn expectBound(step: *Step, chat: *const Tree.Chat, speaker: ParticipantId) HandleError!model.Budget {
    const own = chat.bindings.get(speaker) orelse return error.Unbound;

    for (try taken(step.arena, chat, speaker)) |bound| {
        for (try names(step.arena, bound.binding)) |name| try expectKept(step, name, error.Unbound);
    }

    return own.value.binding.character.budget;
}

/// What the characters of a chat are called by their cards. One without a
/// nickname is left out, and so is one whose card cannot be had: a message
/// that names it is not refused for that.
pub fn nicknames(step: *Step, chat: *const Tree.Chat) HandleError![]const Nickname {
    var whose: std.ArrayList(ParticipantId) = .empty;
    var references: std.ArrayList(model.Reference) = .empty;

    for (chat.bindings.values()) |held| switch (held.value.binding) {
        .human => {},
        .character => |character| if (character.card) |card| {
            try whose.append(step.arena, held.value.participant);
            try references.append(step.arena, card);
        },
    };

    var list: std.ArrayList(Nickname) = .empty;

    for (whose.items, try step.bodiesOf(references.items)) |participant, found| {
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
