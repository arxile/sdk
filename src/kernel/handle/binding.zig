// SPDX-License-Identifier: MPL-2.0

//! The command that binds a participant of a chat, and what a generation
//! takes from the bindings.

const std = @import("std");
const protocol = @import("protocol");

const step_zig = @import("../step.zig");
const tree_zig = @import("../state/tree.zig");

const Allocator = std.mem.Allocator;
const Command = protocol.command.Command;
const HandleError = step_zig.HandleError;
const Kind = protocol.definition.Kind;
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

    const seq: ?u64 = if (chat.bindings.get(params.participant)) |held| held.value.seq else null;

    if (seq != params.expect) {
        step.refused.seq = seq;

        return error.Conflict;
    }

    const wanted = try names(step.arena, params.binding);

    var references = wanted.len;

    for (chat.bindings.values()) |held| {
        // What this binding replaces makes room for it.
        if (held.value.participant.eql(params.participant)) continue;

        references += (try names(step.arena, held.value.binding)).len;
    }

    if (references > step.kernel.limits.references) return error.Full;

    for (wanted) |name| try expectKept(step, name, error.NotFound);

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

/// A version that a binding names, and the kind that its definition has to
/// be of.
const Name = struct {
    kind: Kind,
    reference: model.Reference,
};

/// Every version that `binding` names. A member that holds one is called
/// for its kind, so a kind that a binding gains is found here by itself.
fn names(arena: Allocator, binding: model.Binding) Allocator.Error![]const Name {
    var list: std.ArrayList(Name) = .empty;

    switch (binding) {
        inline else => |members| {
            const info = @typeInfo(@TypeOf(members)).@"struct";

            inline for (info.field_names, info.field_types) |member, Member| switch (Member) {
                ?model.Reference => if (@field(members, member)) |reference| {
                    try list.append(arena, .{ .kind = @field(Kind, member), .reference = reference });
                },
                []const model.Reference => for (@field(members, member)) |reference| {
                    comptime std.debug.assert(std.mem.eql(u8, member, "lorebooks"));

                    try list.append(arena, .{ .kind = .lorebook, .reference = reference });
                },
                model.Budget => {},
                else => @compileError("nothing says whether `" ++ member ++ "` of a binding names a version"),
            };
        },
    }

    return list.items;
}

/// Refuses with `refusal` a version that is gone.
fn expectKept(step: *Step, name: Name, refusal: step_zig.Refusal) HandleError!void {
    const reference = name.reference;

    const definition = try step.definitionOf(reference.definition, .{
        .code = step_zig.code(refusal),
        .needs = reference,
    });

    if (definition.kind != name.kind) return error.InvalidParams;

    if (!definition.versions.contains(reference.version)) {
        step.refused.needs = reference;

        return refusal;
    }
}
