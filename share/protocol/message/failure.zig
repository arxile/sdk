// SPDX-License-Identifier: MIT

//! Why a command was refused. A refused command leaves the state as it was.

const id = @import("../id.zig");
const model = @import("../model.zig");

/// The value of each is its number in JSON-RPC. The specification reserves
/// -32700 and the numbers from -32600 to -32603 for the meanings they have
/// here, and the range from -32000 to -32099 for the server's own.
pub const Code = enum(i32) {
    /// The line is not JSON.
    parse_error = -32700,
    /// The line is JSON and not a request.
    invalid_request = -32600,
    unknown_command = -32601,
    invalid_params = -32602,
    /// The role of the connection does not allow the command.
    forbidden = -32001,
    /// The command names something that does not exist.
    not_found = -32002,
    /// The head of the chat, the binding of the participant, or the latest
    /// version of the definition is not the expected one.
    conflict = -32003,
    /// The chat is generating.
    busy = -32004,
    /// The tree, the chat, or the definition holds as much as it may.
    full = -32005,
    /// The storage holds the tree or the definition in a form that cannot
    /// be read.
    damaged = -32006,
    /// A newer core wrote the tree or the definition, in a form this one
    /// does not know.
    newer = -32007,
    /// The chat has nothing to generate with: the participant has no
    /// binding, or a version that a binding names is gone.
    unbound = -32008,
    /// The core failed on its own account, and the state is as it was.
    failed = -32603,

    comptime {
        const codes = @typeInfo(Code).@"enum";

        for (codes.field_names, codes.field_values) |name, number| switch (number) {
            -32700, -32603...-32600, -32099...-32000 => {},
            else => @compileError("the number of `" ++ name ++ "` is none that JSON-RPC reserves or leaves to a server"),
        };
    }
};

/// A member that does not apply is left out.
pub const Failure = struct {
    code: Code,
    /// The current head, for a `conflict` of a chat.
    head: ?id.NodeId = null,
    /// The latest version, for a `conflict` of a definition.
    version: ?id.VersionId = null,
    /// The number of the change that set the binding, for a `conflict` of
    /// one. Left out as well where the participant has none.
    seq: ?u64 = null,
    /// The version that a binding names and the command cannot have, for
    /// `not_found` and `unbound`, or for the code by which the storage
    /// cannot read its definition.
    needs: ?model.Reference = null,
};
