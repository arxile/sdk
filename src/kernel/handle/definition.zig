// SPDX-License-Identifier: MPL-2.0

//! The commands that change definitions. The storage keeps the bodies, and
//! what a step did to them leaves the kernel as its `Change`.

const std = @import("std");
const protocol = @import("protocol");

const Definition = @import("../state/definition.zig").Definition;
const body_zig = @import("../state/body.zig");
const session = @import("session.zig");
const step_zig = @import("../step.zig");

const Command = protocol.command.Command;
const DefinitionId = protocol.id.DefinitionId;
const HandleError = step_zig.HandleError;
const Reply = protocol.command.Reply;
const Step = step_zig.Step;
const Version = protocol.definition.Version;
const VersionId = protocol.id.VersionId;

/// The definition that `params` names is in the state.
pub fn put(step: *Step, params: Command.DefinitionPut) HandleError!Reply.DefinitionPut {
    const kernel = step.kernel;
    const limits = kernel.limits;

    if (!session.validName(limits, params.name)) return error.InvalidParams;

    const known: ?*Definition = if (params.definition) |id| kernel.definitions.getPtr(id).? else null;

    if (known) |definition| {
        const latest = definition.latest();
        const expected = params.expect orelse return error.InvalidParams;

        if (!latest.eql(expected)) {
            step.conflict.version = latest;

            return error.Conflict;
        }

        if (definition.kind != params.body) return error.InvalidParams;
        if (definition.versions.items.len >= limits.versions) return error.Full;
    } else if (params.expect != null) return error.InvalidParams;

    var walk: body_zig.Walk = .{ .arena = step.arena, .ids = &step.ids, .left = limits.elements };

    const about = try walk.take(params.about);
    const body = try walk.take(params.body);

    if (!try body_zig.sound(step.arena, body)) return error.InvalidParams;

    const id = params.definition orelse step.fresh(DefinitionId, kernel.definitions);

    const version: Version = .{
        .id = freshVersion(step, known),
        .parent = params.expect,
        .created = step.now,
        .name = params.name,
        .about = about,
        .body = body,
    };

    if (protocol.wire.lengthOf(version) > limits.definition_len) return error.InvalidParams;

    step.change = .{ .added = .{ .definition = id, .first = known == null, .version = version } };

    try step.notify(.{ .@"definition.added" = .{
        .definition = id,
        .kind = body,
        .version = .{ .id = version.id, .parent = version.parent, .created = version.created, .name = version.name },
    } });

    if (known) |definition| {
        try definition.versions.append(kernel.gpa, version.id);
    } else {
        var made: Definition = .{ .kind = body };
        errdefer made.deinit(kernel.gpa);

        try made.versions.append(kernel.gpa, version.id);
        try kernel.definitions.put(kernel.gpa, id, made);
    }

    return .{ .definition = id, .version = version.id };
}

/// The definition that `params` names is in the state.
pub fn delete(step: *Step, params: Command.DefinitionDelete) HandleError!Reply.Empty {
    const kernel = step.kernel;
    const definition = kernel.definitions.getPtr(params.definition).?;
    const at = if (params.version) |version| definition.at(version) orelse return error.NotFound else null;

    // Without its last version a definition is nothing.
    const whole = at == null or definition.versions.items.len == 1;
    const version = if (whole) null else params.version;

    step.change = .{ .removed = .{ .definition = params.definition, .version = version } };

    try step.notify(.{ .@"definition.deleted" = .{ .definition = params.definition, .version = version } });

    if (whole) {
        kernel.forget(params.definition);
    } else {
        _ = definition.versions.orderedRemove(at.?);
    }

    return .{};
}

fn freshVersion(step: *Step, known: ?*const Definition) VersionId {
    while (true) {
        const id = step.ids.next(VersionId);
        const definition = known orelse return id;

        if (definition.at(id) == null) return id;
    }
}
