// SPDX-License-Identifier: MPL-2.0

//! One connection over a stream: the protocol as lines of JSON, a message
//! to a line.

const std = @import("std");
const kernel_zig = @import("kernel");
const protocol = @import("protocol");

const inbox_zig = @import("port/inbox.zig");
const runtime_zig = @import("runtime.zig");

const ConnectionId = kernel_zig.ConnectionId;
const Io = std.Io;
const Runtime = runtime_zig.Runtime;

pub const Error = runtime_zig.Error || Io.Cancelable || Io.ConcurrentError || error{ ReadFailed, WriteFailed };

/// The bytes that end a line at most: a carriage return and a line feed.
pub const line_end_len: usize = 2;

/// Serves one client until `reader` ends and the calls that report by
/// themselves have ended, and fails with `WriteFailed` when the client
/// stops taking what is written to it before that. The buffer of `reader`
/// bounds a line, so a host that takes the longest message the runtime
/// layer allows gives it `line_end_len` bytes more than `Options.line_len`.
/// A task reads the stream, so that an answer of a provider is not kept
/// waiting for the next message of the client.
pub fn serve(runtime: *Runtime, role: protocol.model.Role, reader: *Io.Reader, writer: *Io.Writer) Error!void {
    const io = runtime.inbox.io;
    const connection = try runtime.open(role, writer);

    var feed: Feed = .{ .inbox = &runtime.inbox, .connection = connection, .reader = reader };

    var reading = io.concurrent(Feed.run, .{&feed}) catch |err| {
        try runtime.close(connection);

        return err;
    };

    const conversed = converse(runtime, connection);

    // The task ends before the reader and the feed go away. The word to
    // stop goes first, as the inbox asks.
    feed.stop.store(true, .release);
    reading.cancel(io);

    // The connection closes however the conversation ended, and the first
    // failure is the one told.
    const closed = runtime.close(connection);

    try conversed;
    try closed;
}

fn converse(runtime: *Runtime, connection: ConnectionId) Error!void {
    var ended = false;

    while (true) {
        // The runtime layer closes a connection whose client is gone.
        if (!runtime.connected(connection)) return error.WriteFailed;

        // The client said all it had to say, and no call is left that
        // could still bring something for it.
        if (ended and !runtime.calling()) return;

        const arrival = try runtime.inbox.take();
        defer runtime.inbox.free(arrival);

        switch (arrival) {
            .ended => |end| {
                switch (end.how) {
                    .complete => ended = true,
                    .failed => return error.ReadFailed,
                }
            },
            .line, .unread, .call => try runtime.deliver(arrival),
        }
    }
}

/// The task that reads the stream of a client into the inbox.
const Feed = struct {
    inbox: *inbox_zig.Inbox,
    connection: ConnectionId,
    reader: *Io.Reader,
    stop: inbox_zig.Stop = .init(false),

    fn run(feed: *Feed) void {
        // The task was told to stop.
        feed.read() catch {};
    }

    /// Hands over each line until the stream ends.
    fn read(feed: *Feed) Io.Cancelable!void {
        const reader = feed.reader;

        while (true) {
            const taken = reader.takeDelimiter('\n') catch |err| switch (err) {
                error.ReadFailed => return feed.end(.failed),
                error.StreamTooLong => {
                    skipLine(reader) catch return feed.end(.failed);

                    try feed.post(.{ .unread = .{ .connection = feed.connection, .why = .too_long } });

                    continue;
                },
            };

            const whole = taken orelse return feed.end(.complete);

            // A line ends with a line feed, and one carriage return may precede it.
            const line = std.mem.cutSuffix(u8, whole, "\r") orelse whole;

            // A line of nothing is no message.
            if (std.mem.trim(u8, line, " \t").len == 0) continue;

            // The reader takes its buffer back for the next line.
            const bytes = feed.inbox.gpa.dupe(u8, line) catch {
                try feed.post(.{ .unread = .{ .connection = feed.connection, .why = .no_memory } });

                continue;
            };

            try feed.post(.{ .line = .{ .connection = feed.connection, .bytes = bytes } });
        }
    }

    fn end(feed: *Feed, how: inbox_zig.Arrival.Ended.How) Io.Cancelable!void {
        return feed.post(.{ .ended = .{ .connection = feed.connection, .how = how } });
    }

    fn post(feed: *Feed, arrival: inbox_zig.Arrival) Io.Cancelable!void {
        return feed.inbox.post(&feed.stop, arrival);
    }
};

/// Passes over the rest of a line that did not fit, so that what follows
/// it is read as the next message.
fn skipLine(reader: *Io.Reader) error{ReadFailed}!void {
    _ = reader.discardDelimiterInclusive('\n') catch |err| switch (err) {
        error.ReadFailed => return error.ReadFailed,
        // The stream ended inside the line.
        error.EndOfStream => {},
    };
}
