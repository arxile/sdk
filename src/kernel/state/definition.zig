// SPDX-License-Identifier: MPL-2.0

//! What the kernel knows of a definition: its kind and which versions it
//! has. Their bodies stay in the storage. The state holds only the
//! definitions that a command asked for, and what it forgets is read again.

const std = @import("std");
const protocol = @import("protocol");

const Allocator = std.mem.Allocator;
const Kind = protocol.definition.Kind;
const VersionId = protocol.id.VersionId;

pub const Definition = struct {
    kind: Kind,
    /// In the order they were made, and never empty.
    versions: std.array_hash_map.Auto(VersionId, void) = .empty,

    pub fn deinit(definition: *Definition, gpa: Allocator) void {
        definition.versions.deinit(gpa);
    }

    pub fn latest(definition: *const Definition) VersionId {
        const versions = definition.versions.keys();

        return versions[versions.len - 1];
    }
};
