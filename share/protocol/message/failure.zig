// SPDX-License-Identifier: MIT

//! Why a command was refused. A refused command leaves the state as it was.

const id = @import("../id.zig");

pub const Code = enum {
    /// The line is not JSON.
    parse_error,
    /// The line is JSON and not a request.
    invalid_request,
    unknown_command,
    invalid_params,
    /// The role of the connection does not allow the command.
    forbidden,
    /// The command names something that does not exist.
    not_found,
    /// The head is not the expected one.
    conflict,
    /// The chat is generating.
    busy,
    /// The tree holds as much as it may.
    full,
    /// The core failed on its own account, and the state is as it was.
    failed,
};

pub const Failure = struct {
    code: Code,
    /// The current head, for `conflict`.
    head: ?id.NodeId = null,
};
