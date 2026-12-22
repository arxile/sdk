// SPDX-License-Identifier: MIT

//! Why a command was refused. A refused command leaves the state as it was.

const id = @import("../id.zig");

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
    /// The head of the chat, or the latest version of the definition, is
    /// not the expected one.
    conflict = -32003,
    /// The chat is generating.
    busy = -32004,
    /// The tree or the definition holds as much as it may.
    full = -32005,
    /// The storage holds the tree or the definition in a form that cannot
    /// be read.
    damaged = -32006,
    /// A newer core wrote the tree or the definition, in a form this one
    /// does not know.
    newer = -32007,
    /// The core failed on its own account, and the state is as it was.
    failed = -32603,
};

pub const Failure = struct {
    code: Code,
    /// The current head, for a `conflict` of a chat.
    head: ?id.NodeId = null,
    /// The latest version, for a `conflict` of a definition.
    version: ?id.VersionId = null,
};
