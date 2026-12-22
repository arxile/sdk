// SPDX-License-Identifier: MPL-2.0

//! The one way into the thread that steps the kernel. A task beside it,
//! one that reads what a client sends or carries a call to a provider,
//! hands over what it brings and waits until the thread takes it, so
//! nothing piles up between them and nothing is taken out of order.

const std = @import("std");
const effects = @import("effects");
const kernel_zig = @import("kernel");
const protocol = @import("protocol");

const Allocator = std.mem.Allocator;
const Category = effects.Category;
const ConnectionId = kernel_zig.ConnectionId;
const GenerationId = protocol.id.GenerationId;
const Io = std.Io;

pub const Arrival = union(enum) {
    line: Line,
    unread: Unread,
    ended: Ended,
    call: Call,

    /// A message of a client: a line without its end.
    pub const Line = struct {
        connection: ConnectionId,
        bytes: []const u8,
    };

    /// A message of a client that could not be taken.
    pub const Unread = struct {
        connection: ConnectionId,
        why: enum { no_memory, too_long },
    };

    /// The stream of a client came to its end, or failed.
    pub const Ended = struct {
        connection: ConnectionId,
        how: How,

        pub const How = enum { complete, failed };
    };
};

/// What a call to a provider has come to.
pub const Call = struct {
    generation: GenerationId,
    what: What,

    pub const What = union(enum) {
        /// Bytes of the answer. They stay as they are until the thread is
        /// done with the arrival, since what it reads of them may lie in
        /// them.
        chunk: []const u8,
        ended,
        failed: Category,
        /// An answer that is no success, with as much of its body as the
        /// host lets a transport read.
        refused: Refused,
    };

    pub const Refused = struct {
        status: u16,
        body: []const u8,
    };
};

/// The word of the thread that it wants no more from a task. It is set
/// before the task is canceled: a read that is canceled may tell its task
/// of a failure and nothing of the cancelation, and the task would then
/// wait to report it to the thread that waits for the task to end.
pub const Stop = std.atomic.Value(bool);

pub const Inbox = struct {
    /// Owns the bytes of every arrival. Tasks allocate from it beside the
    /// thread, so it is safe to use from several threads.
    gpa: Allocator,
    io: Io,
    /// It holds nothing itself: a task that posts waits for the thread.
    queue: Io.Queue(Arrival) = .init(&.{}),

    /// Hands `arrival` to the thread and returns once it was taken. The
    /// bytes of the arrival, which `gpa` allocated, are the inbox's from
    /// here on, whether the call fails or not.
    pub fn post(inbox: *Inbox, stop: *const Stop, arrival: Arrival) Io.Cancelable!void {
        errdefer inbox.free(arrival);

        if (stop.load(.acquire)) return error.Canceled;

        inbox.queue.putOne(inbox.io, arrival) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            // Nothing closes the queue.
            error.Closed => unreachable,
        };
    }

    /// Waits for the next arrival. The thread frees it when it is done.
    pub fn take(inbox: *Inbox) Io.Cancelable!Arrival {
        return inbox.queue.getOne(inbox.io) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Closed => unreachable,
        };
    }

    pub fn free(inbox: *Inbox, arrival: Arrival) void {
        switch (arrival) {
            .line => |line| inbox.gpa.free(line.bytes),
            .call => |call| switch (call.what) {
                .chunk => |bytes| inbox.gpa.free(bytes),
                .refused => |refused| inbox.gpa.free(refused.body),
                .ended, .failed => {},
            },
            .unread, .ended => {},
        }
    }
};

const testing = std.testing;

fn feed(inbox: *Inbox, stop: *const Stop, texts: []const []const u8) void {
    const generation: GenerationId = .{ .bytes = @splat(1) };

    for (texts) |text| {
        const bytes = inbox.gpa.dupe(u8, text) catch return;

        inbox.post(stop, .{ .call = .{ .generation = generation, .what = .{ .chunk = bytes } } }) catch return;
    }
}

test "a task hands over what it brings in order, and waits for the thread to take it" {
    const io = testing.io;

    var inbox: Inbox = .{ .gpa = testing.allocator, .io = io };
    var stop: Stop = .init(false);
    var feeding = try io.concurrent(feed, .{ &inbox, &stop, &.{ "one", "two", "three" } });
    defer feeding.cancel(io);

    for ([_][]const u8{ "one", "two" }) |expected| {
        const arrival = try inbox.take();
        defer inbox.free(arrival);

        try testing.expectEqualStrings(expected, arrival.call.what.chunk);
    }

    // The task waits with the third, and gives its bytes back when it is
    // told to stop.
    stop.store(true, .release);
}

test "a task that was told to stop posts nothing" {
    var inbox: Inbox = .{ .gpa = testing.allocator, .io = testing.io };
    var stop: Stop = .init(true);

    const bytes = try testing.allocator.dupe(u8, "late");
    const generation: GenerationId = .{ .bytes = @splat(1) };

    try testing.expectError(error.Canceled, inbox.post(&stop, .{ .call = .{
        .generation = generation,
        .what = .{ .chunk = bytes },
    } }));
}
