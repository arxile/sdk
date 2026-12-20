// SPDX-License-Identifier: MPL-2.0

//! One connection over a stream: the protocol as lines of JSON, a message
//! to a line.

const std = @import("std");
const protocol = @import("protocol");
const kernel_zig = @import("kernel");

const runtime_zig = @import("runtime.zig");

const Runtime = runtime_zig.Runtime;

pub const Error = runtime_zig.Error || error{ ReadFailed, WriteFailed };

/// The bytes that end a line at most: a carriage return and a line feed.
pub const line_end_len = 2;

/// Serves one client until `reader` ends, and fails with `WriteFailed` when
/// the client stops taking what is written to it before that. The buffer
/// of `reader` bounds a line, so a host that takes the longest message the
/// runtime layer allows gives it `line_end_len` bytes more than
/// `Options.line_len`.
pub fn serve(runtime: *Runtime, role: protocol.model.Role, reader: *std.Io.Reader, writer: *std.Io.Writer) Error!void {
    const connection = try runtime.open(role, writer);
    const conversed = converse(runtime, connection, reader);

    // The connection closes however the conversation ended, and the first
    // failure is the one told.
    const closed = runtime.close(connection);

    try conversed;
    try closed;
}

fn converse(runtime: *Runtime, connection: kernel_zig.ConnectionId, reader: *std.Io.Reader) Error!void {
    while (true) {
        // The runtime layer closes a connection whose client is gone.
        if (!runtime.connected(connection)) return error.WriteFailed;

        const taken = reader.takeDelimiter('\n') catch |err| switch (err) {
            error.ReadFailed => return error.ReadFailed,
            error.StreamTooLong => {
                try skipLine(reader);
                try runtime.refuseOverlong(connection);

                continue;
            },
        };

        const whole = taken orelse return;

        // A line ends with a line feed, and one carriage return may precede it.
        const line = if (std.mem.endsWith(u8, whole, "\r")) whole[0 .. whole.len - 1] else whole;

        // A line of nothing is no message.
        if (std.mem.trim(u8, line, " \t").len == 0) continue;

        try runtime.receive(connection, line);
        try runtime.pump();
    }
}

/// Passes over the rest of a line that did not fit, so that what follows
/// it is read as the next message.
fn skipLine(reader: *std.Io.Reader) error{ReadFailed}!void {
    _ = reader.discardDelimiterInclusive('\n') catch |err| switch (err) {
        error.ReadFailed => return error.ReadFailed,
        // The stream ended inside the line.
        error.EndOfStream => {},
    };
}
