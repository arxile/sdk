// SPDX-License-Identifier: MIT

//! Notices: the events of what belongs to no tree. A notice carries no
//! number, because nobody builds a view from notices alone: a client lists
//! first and hears what changes after.

const definition = @import("../definition.zig");
const id = @import("../id.zig");

pub const Name = enum {
    @"definition.added",
    @"definition.deleted",
};

pub const Notice = union(Name) {
    @"definition.added": DefinitionAdded,
    @"definition.deleted": DefinitionDeleted,

    pub const DefinitionAdded = struct {
        definition: id.DefinitionId,
        kind: definition.Kind,
        version: definition.Label,
    };

    pub const DefinitionDeleted = struct {
        definition: id.DefinitionId,
        /// Null when the definition is gone with every version.
        version: ?id.VersionId,
    };
};
