// SPDX-License-Identifier: MPL-2.0

//! The commands that change definitions. The storage keeps the bodies, and
//! what a step did to them leaves the kernel as its `Change`.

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

pub fn put(step: *Step, params: Command.DefinitionPut) HandleError!Reply.DefinitionPut {
    const kernel = step.kernel;
    const limits = kernel.limits;

    if (!session.validName(limits, params.name)) return error.InvalidParams;

    const known: ?*Definition = if (params.definition) |id| try step.definitionOf(id, .{ .code = .not_found }) else null;

    if (known) |definition| {
        const latest = definition.latest();
        const expected = params.expect orelse return error.InvalidParams;

        if (!latest.eql(expected)) {
            step.refused.version = latest;

            return error.Conflict;
        }

        if (definition.kind != params.body) return error.InvalidParams;
        if (definition.versions.count() >= limits.versions) return error.Full;
    } else if (params.expect != null) return error.InvalidParams;

    var walk: body_zig.Walk = .{ .arena = step.arena, .ids = &step.ids, .left = limits.elements };

    const about = try walk.take(params.about);
    const body = try walk.take(params.body);

    if (!try body_zig.sound(step.arena, body)) return error.InvalidParams;

    const id = params.definition orelse step.fresh(DefinitionId, kernel.definitions);

    const version: Version = .{
        .id = if (known) |definition| step.fresh(VersionId, definition.versions) else step.ids.next(VersionId),
        .parent = params.expect,
        .created = step.moment.time,
        .name = params.name,
        .about = about,
        .body = body,
    };

    if (protocol.wire.lengthOf(version) > limits.definition_len) return error.InvalidParams;

    step.change = .{ .added = .{ .definition = id, .version = version } };

    try step.notify(.{ .@"definition.added" = .{
        .definition = id,
        .kind = body,
        .version = .{ .id = version.id, .parent = version.parent, .created = version.created, .name = version.name },
    } });

    if (known) |definition| {
        try definition.versions.put(kernel.gpa, version.id, {});
    } else {
        var made: Definition = .{ .kind = body };
        errdefer made.deinit(kernel.gpa);

        try made.versions.put(kernel.gpa, version.id, {});
        try kernel.definitions.put(kernel.gpa, id, made);
    }

    return .{ .definition = id, .version = version.id };
}

/// A chat that is bound to what goes is not asked: it may lie in a tree
/// that is closed. Its next generation is refused and says why.
pub fn delete(step: *Step, params: Command.DefinitionDelete) HandleError!Reply.Empty {
    const definition = try step.definitionOf(params.definition, .{ .code = .not_found });

    if (params.version) |version| {
        if (!definition.versions.contains(version)) return error.NotFound;
    }

    // Null for the whole definition, which is nothing without its last
    // version.
    const removed: ?VersionId = if (definition.versions.count() == 1) null else params.version;

    step.change = .{ .removed = .{ .definition = params.definition, .version = removed } };

    try step.notify(.{ .@"definition.deleted" = .{ .definition = params.definition, .version = removed } });

    if (removed) |version| {
        _ = definition.versions.orderedRemove(version);
    } else {
        step.kernel.forget(params.definition);
    }

    return .{};
}
