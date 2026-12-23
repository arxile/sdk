// SPDX-License-Identifier: MPL-2.0

//! A provider on a port of this machine, for the tests of the transport
//! and of what drives it. It answers each call as a test tells it to.

const std = @import("std");

const Io = std.Io;
const testing = std.testing;

/// Time that a sleep of the machine does not move, as the transport counts it.
const clock: Io.Clock = .awake;

pub const Peer = struct {
    io: Io,
    listener: Io.net.Server,
    /// What the peer does with each connection it accepts, in their order.
    behaviors: []const Behavior,
    /// Holds the address and what the peer saw of its last call.
    arena: std.heap.ArenaAllocator,
    address: []const u8,
    seen: Seen = .{},
    serving: Io.Future(void) = undefined,

    /// The chunks of an answer, and the body of one that is no success.
    pub const one: []const u8 = "data: one\n\n";
    pub const two: []const u8 = "data: two\n\n";
    pub const refusal: []const u8 = "Slow down.\n";

    pub const Behavior = union(enum) {
        /// One chunk, and the connection closes in the middle of the answer.
        cut,
        /// The connection closes before the peer read anything.
        drop,
        /// A redirect to another path of the peer.
        redirect,
        /// An answer that is no success.
        refuse,
        /// This answer in one chunk, and a proper end.
        say: []const u8,
        /// No answer at all.
        silent,
        /// One chunk, and then nothing.
        stall,
        /// Two chunks with a pause between them, and a proper end.
        stream,
    };

    pub const Seen = struct {
        target: []const u8 = "",
        body: []const u8 = "",
        key: ?[]const u8 = null,
        authorization: ?[]const u8 = null,
        agent: ?[]const u8 = null,
        content_type: ?[]const u8 = null,
        accept_encoding: ?[]const u8 = null,
    };

    const Named = enum { @"accept-encoding", authorization, @"content-type", @"user-agent", @"x-api-key" };

    /// The task of the peer points to it, so it is set up where it stays.
    /// `behaviors` outlives the peer.
    pub fn start(peer: *Peer, io: Io, behaviors: []const Behavior) !void {
        const loopback: Io.net.IpAddress = .{ .ip4 = .loopback(0) };

        peer.* = .{
            .io = io,
            .listener = try loopback.listen(io, .{ .reuse_address = true }),
            .behaviors = behaviors,
            .arena = .init(testing.allocator),
            .address = "",
        };
        errdefer peer.listener.deinit(io);
        errdefer peer.arena.deinit();

        peer.address = try peer.arena.allocator().print("http://{f}", .{peer.listener.socket.address});

        peer.serving = try io.concurrent(run, .{peer});
    }

    pub fn deinit(peer: *Peer) void {
        peer.stop();
        peer.listener.deinit(peer.io);
        peer.arena.deinit();
    }

    /// Ends the task, after which what the peer saw may be read.
    pub fn stop(peer: *Peer) void {
        peer.serving.cancel(peer.io);
    }

    fn run(peer: *Peer) void {
        for (peer.behaviors) |behavior| {
            peer.answer(behavior) catch |err| switch (err) {
                // The test ended the peer.
                error.Canceled => return,
                // The call went away, and the next one is answered.
                else => {},
            };
        }
    }

    fn answer(peer: *Peer, behavior: Behavior) !void {
        const io = peer.io;
        const arena = peer.arena.allocator();
        const stream = try peer.listener.accept(io);
        defer stream.close(io);

        if (behavior == .drop) return;

        var in: [8192]u8 = undefined;
        var out: [1024]u8 = undefined;
        var reader = stream.reader(io, &in);
        var writer = stream.writer(io, &out);
        var server: std.http.Server = .init(&reader.interface, &writer.interface);
        var request = try server.receiveHead();
        var headers = request.iterateHeaders();

        peer.seen.target = try arena.dupe(u8, request.head.target);

        while (headers.next()) |header| {
            const value = try arena.dupe(u8, header.value);

            switch (std.meta.stringToEnum(Named, header.name) orelse continue) {
                .@"x-api-key" => peer.seen.key = value,
                .authorization => peer.seen.authorization = value,
                .@"user-agent" => peer.seen.agent = value,
                .@"content-type" => peer.seen.content_type = value,
                .@"accept-encoding" => peer.seen.accept_encoding = value,
            }
        }

        var body: [1024]u8 = undefined;

        peer.seen.body = try request.readerExpectNone(&body).allocRemaining(arena, .limited(64 << 10));

        const w = &writer.interface;
        const streaming = "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ntransfer-encoding: chunked\r\n\r\n";
        const end = "0\r\n\r\n";

        switch (behavior) {
            .drop => unreachable,
            .stream => {
                try w.writeAll(streaming);
                try chunk(w, one);
                try io.sleep(.fromMilliseconds(20), clock);
                try chunk(w, two);
                try w.writeAll(end);
                try w.flush();
            },
            .say => |text| {
                try w.writeAll(streaming);
                try chunk(w, text);
                try w.writeAll(end);
                try w.flush();
            },
            .stall => {
                try w.writeAll(streaming);
                try chunk(w, one);
                try io.sleep(.fromSeconds(60), clock);
            },
            .silent => try io.sleep(.fromSeconds(60), clock),
            .refuse => {
                try w.print("HTTP/1.1 429 Too Many Requests\r\ncontent-type: application/json\r\ncontent-length: {d}\r\n\r\n{s}", .{
                    refusal.len,
                    refusal,
                });
                try w.flush();
            },
            .redirect => {
                try w.print("HTTP/1.1 302 Found\r\nlocation: {s}/elsewhere\r\ncontent-length: 0\r\n\r\n", .{peer.address});
                try w.flush();
            },
            .cut => {
                try w.writeAll(streaming);
                try chunk(w, one);
            },
        }
    }

    fn chunk(w: *Io.Writer, data: []const u8) !void {
        try w.print("{x}\r\n{s}\r\n", .{ data.len, data });
        try w.flush();
    }
};
