// SPDX-License-Identifier: MPL-2.0

//! A transport that calls a provider over HTTP. Each call is a task that
//! sends the request and hands the answer to the inbox as it arrives, and
//! beside it a second task ends the call when the provider stays silent.

const std = @import("std");
const effects = @import("effects");
const protocol = @import("protocol");

const inbox_zig = @import("../inbox.zig");

const Allocator = std.mem.Allocator;
const Call = inbox_zig.Call;
const Category = protocol.event.Body.GenerationFailed.Category;
const GenerationId = protocol.id.GenerationId;
const HostName = std.Io.net.HostName;
const Inbox = inbox_zig.Inbox;
const Io = std.Io;

/// What a call names its client as. The default of the standard client
/// names the toolchain and its version.
const client_name = "arxile";

/// The bytes of an answer that one read may bring.
const transfer_len = 16 << 10;

/// Time that stands still while the machine sleeps, so that a sleep is no
/// silence of the provider.
const clock: Io.Clock = .awake;

/// Where the calls go.
pub const Endpoint = struct {
    /// The address that the path of a call follows, without a final slash.
    address: []const u8,
    /// The key of the connection; null for an endpoint that asks for none.
    key: ?[]const u8,

    pub const Error = error{
        /// The text is no address of an endpoint.
        InvalidAddress,
        /// The address is plain HTTP to another machine, which would show
        /// the key and the conversation to everyone between the two.
        PlainAddress,
        /// The key holds a byte that no header carries, such as the end
        /// of a line that a variable of the environment was set with.
        InvalidKey,
    };

    /// `address` and `key` outlive the endpoint.
    pub fn init(address: []const u8, key: ?[]const u8) Error!Endpoint {
        // A key travels as the value of a header, where the end of a line
        // would begin a header of its own.
        for (key orelse "") |byte| {
            if (!std.ascii.isPrint(byte) or byte == ' ') return error.InvalidKey;
        }

        const trimmed = std.mem.trimEnd(u8, address, "/");
        const uri = std.Uri.parse(trimmed) catch return error.InvalidAddress;

        // A query or a fragment would swallow the path of a call, and a
        // user in an address is a secret in the wrong place.
        if (uri.query != null or uri.fragment != null or uri.user != null or uri.password != null) {
            return error.InvalidAddress;
        }

        const scheme = std.meta.stringToEnum(enum { http, https }, uri.scheme) orelse return error.InvalidAddress;

        var buffer: [HostName.max_len]u8 = undefined;

        const host = HostName.fromUri(uri, &buffer) catch return error.InvalidAddress;

        switch (scheme) {
            .https => {},
            .http => if (!local(host.bytes)) return error.PlainAddress,
        }

        return .{ .address = trimmed, .key = key };
    }

    /// Whether a host is this machine. The name of a host holds no address
    /// of the sixth version, which an address writes in brackets.
    fn local(host: []const u8) bool {
        const address = Io.net.IpAddress.parse(host, 0) catch return std.ascii.eqlIgnoreCase(host, "localhost");

        return switch (address) {
            .ip4 => |ip4| ip4.bytes[0] == 127,
            .ip6 => false,
        };
    }
};

/// The bounds of what a call takes. The host sets them.
pub const Limits = struct {
    /// How long a provider may stay silent before its call ends as
    /// unavailable: from the start of a call to its answer, and between
    /// two reads of the answer.
    silence: Io.Duration = .fromSeconds(120),
    /// The bytes read of an answer that is no success.
    refusal_len: usize = 64 << 10,
};

pub const Http = struct {
    /// Allocates from the tasks beside the thread of the host, so it is
    /// safe to use from several threads.
    gpa: Allocator,
    io: Io,
    endpoint: Endpoint,
    limits: Limits,
    client: std.http.Client,
    /// The calls in progress. A call stays here until the host ends it,
    /// its own end included.
    tasks: std.array_hash_map.Auto(GenerationId, *Task) = .empty,

    pub fn init(gpa: Allocator, io: Io, endpoint: Endpoint, limits: Limits) Http {
        return .{
            .gpa = gpa,
            .io = io,
            .endpoint = endpoint,
            .limits = limits,
            // The client keeps no connection for a later call. It would
            // keep one whose request failed while it was sent, and give
            // that dead connection to every call after it.
            .client = .{ .allocator = gpa, .io = io, .connection_pool = .{ .free_size = 0 } },
        };
    }

    pub fn deinit(http: *Http) void {
        for (http.tasks.values()) |task| task.end();

        http.tasks.deinit(http.gpa);
        http.client.deinit();
    }

    /// Begins a call, whose reports go to `inbox`. The transport stays
    /// where it is from the first call on, because the tasks point to it.
    pub fn start(
        http: *Http,
        inbox: *Inbox,
        generation: GenerationId,
        call: effects.format.Call,
    ) (Allocator.Error || Io.ConcurrentError)!void {
        try http.tasks.ensureUnusedCapacity(http.gpa, 1);

        const task = try Task.create(http, inbox, generation, call);

        task.calling = http.io.concurrent(Task.run, .{task}) catch |err| {
            task.destroy();

            return err;
        };

        task.watching = http.io.concurrent(Task.watch, .{task}) catch |err| {
            task.stop.store(true, .release);
            task.calling.cancel(http.io);
            task.destroy();

            return err;
        };

        http.tasks.putAssumeCapacityNoClobber(generation, task);
    }

    /// Ends a call without a report. A call that has ended is passed over.
    pub fn cancel(http: *Http, generation: GenerationId) void {
        const entry = http.tasks.fetchOrderedRemove(generation) orelse return;

        entry.value.end();
    }
};

const Task = struct {
    http: *Http,
    inbox: *Inbox,
    generation: GenerationId,
    /// Holds the copy of the call that the tasks read.
    arena: std.heap.ArenaAllocator,
    url: []const u8,
    headers: []const std.http.Header,
    /// The value of the header that carries the key. The task wipes this
    /// copy when it ends; the key of the endpoint and the buffers of the
    /// connection hold others.
    secret: []u8,
    body: []u8,
    stop: inbox_zig.Stop = .init(false),
    /// When the provider was last heard, in milliseconds of `clock`.
    heard: std.atomic.Value(i64),
    calling: Io.Future(void) = undefined,
    watching: Io.Future(void) = undefined,

    fn create(http: *Http, inbox: *Inbox, generation: GenerationId, call: effects.format.Call) Allocator.Error!*Task {
        const task = try http.gpa.create(Task);
        errdefer http.gpa.destroy(task);

        var arena: std.heap.ArenaAllocator = .init(http.gpa);
        errdefer arena.deinit();

        const allocator = arena.allocator();
        const key: ?effects.format.Call.Key = if (http.endpoint.key == null) null else call.key;
        const headers = try allocator.alloc(std.http.Header, call.headers.len + @intFromBool(key != null));

        for (call.headers, headers[0..call.headers.len]) |header, *copy| {
            copy.* = .{ .name = try allocator.dupe(u8, header.name), .value = try allocator.dupe(u8, header.value) };
        }

        const secret: []u8 = if (key) |travels| secret: {
            const value = try std.mem.concat(allocator, u8, &.{ travels.prefix, http.endpoint.key.? });

            headers[call.headers.len] = .{ .name = try allocator.dupe(u8, travels.header), .value = value };

            break :secret value;
        } else &.{};
        errdefer std.crypto.secureZero(u8, secret);

        const url = try std.mem.concat(allocator, u8, &.{ http.endpoint.address, call.path });
        const body = try allocator.dupe(u8, call.body);

        // The arena moves into the task after everything it allocated.
        task.* = .{
            .http = http,
            .inbox = inbox,
            .generation = generation,
            .arena = arena,
            .url = url,
            .headers = headers,
            .secret = secret,
            .body = body,
            .heard = .init(now(http.io)),
        };

        return task;
    }

    fn destroy(task: *Task) void {
        const gpa = task.http.gpa;

        std.crypto.secureZero(u8, task.secret);

        task.arena.deinit();
        gpa.destroy(task);
    }

    /// Ends both tasks and frees the call. The word to stop goes first,
    /// since a task that was canceled inside a read hears of a failure
    /// and would wait to report it. The thread waits here for the tasks
    /// to end, which a read and a write do at once; a call that still
    /// looks its host up ends when the resolver of the system answers.
    fn end(task: *Task) void {
        const io = task.http.io;

        task.stop.store(true, .release);
        task.calling.cancel(io);
        task.watching.cancel(io);
        task.destroy();
    }

    fn now(io: Io) i64 {
        return Io.Timestamp.now(io, clock).toMilliseconds();
    }

    fn hear(task: *Task) void {
        task.heard.store(now(task.http.io), .release);
    }

    fn post(task: *Task, what: Call.What) Io.Cancelable!void {
        return task.inbox.post(&task.stop, .{ .call = .{ .generation = task.generation, .what = what } });
    }

    fn run(task: *Task) void {
        const what: Call.What = task.carry() catch |err| switch (err) {
            error.Canceled => return,
            else => |fault| .{ .failed = category(fault) },
        };

        task.post(what) catch {};
    }

    /// Carries the call to its end and returns how it ended. The chunks
    /// of an answer go to the inbox on the way.
    fn carry(task: *Task) !Call.What {
        const http = task.http;
        const gpa = http.gpa;

        var request = try http.client.request(.POST, try .parse(task.url), .{
            // A redirect is answered as any answer that is no success:
            // the standard client keeps the key across hosts of one
            // parent domain, and a provider has no reason to redirect.
            .redirect_behavior = .unhandled,
            // The connection closes with the call, so that ending a call
            // in the middle of its answer reads nothing more of it.
            .keep_alive = false,
            .headers = .{
                .user_agent = .{ .override = client_name },
                .accept_encoding = .{ .override = "identity" },
            },
            // The standard client never sends the headers it calls
            // privileged, so the key travels with the others.
            .extra_headers = task.headers,
        });
        defer request.deinit();

        task.hear();

        try request.sendBodyComplete(task.body);

        var response = try request.receiveHead(&.{});

        task.hear();

        const status: u16 = @backingInt(response.head.status);
        const success = response.head.status.class() == .success;

        // The call asked for no compression.
        if (response.head.content_encoding != .identity) return .{ .failed = .invalid_response };

        var transfer: [transfer_len]u8 = undefined;
        const reader = response.reader(&transfer);

        if (!success) {
            const buffer = try gpa.alloc(u8, http.limits.refusal_len);
            defer gpa.free(buffer);

            const len = reader.readSliceShort(buffer) catch return response.bodyErr() orelse error.ReadFailed;

            return .{ .refused = .{ .status = status, .body = try gpa.dupe(u8, buffer[0..len]) } };
        }

        while (true) {
            const bytes = reader.peekGreedy(1) catch |err| switch (err) {
                error.EndOfStream => return .ended,
                error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
            };

            task.hear();

            const chunk = try gpa.dupe(u8, bytes);

            reader.toss(bytes.len);

            try task.post(.{ .chunk = chunk });
        }
    }

    /// Ends the call as unavailable once the provider was silent for as
    /// long as the host allows, or it would hold its chat busy for good.
    fn watch(task: *Task) void {
        const io = task.http.io;
        const limit = task.http.limits.silence.toMilliseconds();

        while (true) {
            const quiet = now(io) - task.heard.load(.acquire);

            if (quiet >= limit) break;

            io.sleep(.fromMilliseconds(limit - quiet), clock) catch return;
        }

        task.post(.{ .failed = .unavailable }) catch {};
    }
};

/// The kind of the fault behind a call that did not come to an answer.
fn category(fault: anyerror) Category {
    return switch (fault) {
        // The core could not make the call.
        error.OutOfMemory,
        error.CertificateBundleLoadFailure,
        error.UnsupportedUriScheme,
        error.UriMissingHost,
        error.InvalidHostName,
        => .internal,
        // The provider answered with what is no HTTP.
        error.HttpHeadersInvalid,
        error.HttpHeadersOversize,
        error.HttpChunkInvalid,
        error.HttpContentEncodingUnsupported,
        => .invalid_response,
        // Everything else is a provider that could not be reached or
        // went away: a name that does not resolve, a refused connection,
        // a read that failed, and a handshake that failed, which is all
        // the standard client tells of a certificate that does not hold.
        else => .unavailable,
    };
}

const testing = std.testing;

test "an address is checked before any call goes to it" {
    const valid = [_][]const u8{
        "https://api.example.com",
        "https://api.example.com/",
        "https://api.example.com:8443/v1",
        "http://127.0.0.1:8080",
        "http://127.8.9.1",
        "http://localhost:11434/v1",
        "http://LOCALHOST",
    };

    for (valid) |address| _ = try Endpoint.init(address, null);

    const invalid = [_][]const u8{
        "",
        "api.example.com",
        "ftp://example.com",
        "https://",
        "https://example.com?key=1",
        "https://example.com/#top",
        "https://user:word@example.com",
    };

    for (invalid) |address| try testing.expectError(error.InvalidAddress, Endpoint.init(address, null));

    const plain = [_][]const u8{
        "http://api.example.com",
        "http://192.168.1.10:8080",
        "http://128.0.0.1",
        "http://localhost.example.com",
    };

    for (plain) |address| try testing.expectError(error.PlainAddress, Endpoint.init(address, null));

    const keys = [_][]const u8{ "sk-1\r\n", "sk-1\n", "sk 1", "sk-\x00", "sk-\xff", "sk-1\r\nx-other: 1" };

    for (keys) |key| try testing.expectError(error.InvalidKey, Endpoint.init("https://api.example.com", key));

    _ = try Endpoint.init("https://api.example.com", "sk-A_b.9+/=~");

    try testing.expectEqualStrings("https://api.example.com/v1", (try Endpoint.init("https://api.example.com/v1//", null)).address);
}

const Peer = @import("peer.zig").Peer;

/// A transport that calls a peer, and the inbox its calls report to.
const Bench = struct {
    peer: Peer,
    inbox: Inbox,
    http: Http,
    /// Holds what the test keeps of the arrivals.
    arena: std.heap.ArenaAllocator,

    const generation: GenerationId = .{ .bytes = @splat(7) };

    const asked: effects.format.Call = .{
        .path = "/v1/messages",
        .headers = &.{.{ .name = "content-type", .value = "application/json" }},
        .key = .{ .header = "x-api-key", .prefix = "key " },
        .body = "{\"stream\":true}",
    };

    /// A limit that no test here waits out, which ends a call that hangs
    /// where a test would hang with it.
    const patient: Limits = .{ .silence = .fromSeconds(5) };

    /// The tasks point to the bench, so it is set up where it stays.
    fn start(bench: *Bench, behaviors: []const Peer.Behavior, key: ?[]const u8, limits: Limits) !void {
        const io = testing.io;

        try bench.peer.start(io, behaviors);
        errdefer bench.peer.deinit();

        bench.inbox = .{ .gpa = testing.allocator, .io = io };
        bench.http = .init(testing.allocator, io, try .init(bench.peer.address, key), limits);
        bench.arena = .init(testing.allocator);
    }

    fn deinit(bench: *Bench) void {
        bench.http.deinit();
        bench.peer.deinit();
        bench.arena.deinit();
    }

    fn call(bench: *Bench) !void {
        try bench.http.start(&bench.inbox, generation, asked);
    }

    /// Takes what the call brings until it brings something other than a
    /// chunk, and returns that with the chunks before it joined.
    fn outcome(bench: *Bench) !struct { Call.What, []const u8 } {
        const arena = bench.arena.allocator();

        var text: std.ArrayList(u8) = .empty;

        while (true) {
            const arrival = try bench.inbox.take();
            defer bench.inbox.free(arrival);

            try testing.expect(arrival.call.generation.eql(generation));

            switch (arrival.call.what) {
                .chunk => |bytes| try text.appendSlice(arena, bytes),
                .refused => |refused| return .{
                    .{ .refused = .{ .status = refused.status, .body = try arena.dupe(u8, refused.body) } },
                    text.items,
                },
                .ended, .failed => return .{ arrival.call.what, text.items },
            }
        }
    }
};

test "an answer arrives as it is sent, and the call carries its key and names its client" {
    var bench: Bench = undefined;

    try bench.start(&.{.stream}, "secret", Bench.patient);
    defer bench.deinit();

    try bench.call();

    const what, const text = try bench.outcome();

    try testing.expectEqual(.ended, std.meta.activeTag(what));
    try testing.expectEqualStrings("data: one\n\ndata: two\n\n", text);

    bench.peer.stop();

    const seen = bench.peer.seen;

    try testing.expectEqualStrings("/v1/messages", seen.target);
    try testing.expectEqualStrings("{\"stream\":true}", seen.body);
    try testing.expectEqualStrings("key secret", seen.key.?);
    try testing.expectEqualStrings(client_name, seen.agent.?);
    try testing.expectEqualStrings("application/json", seen.content_type.?);
    try testing.expectEqualStrings("identity", seen.accept_encoding.?);
}

test "an endpoint without a key is sent none" {
    var bench: Bench = undefined;

    try bench.start(&.{.stream}, null, Bench.patient);
    defer bench.deinit();

    try bench.call();

    _ = try bench.outcome();

    bench.peer.stop();

    try testing.expectEqual(null, bench.peer.seen.key);
}

test "an answer that is no success is handed over with its status and its body" {
    var bench: Bench = undefined;

    try bench.start(&.{.refuse}, "secret", Bench.patient);
    defer bench.deinit();

    try bench.call();

    const what, const text = try bench.outcome();

    try testing.expectEqual(@as(u16, 429), what.refused.status);
    try testing.expectEqualStrings("Slow down.\n", what.refused.body);
    try testing.expectEqualStrings("", text);
}

test "a redirect is handed over and not followed" {
    var bench: Bench = undefined;

    try bench.start(&.{.redirect}, "secret", Bench.patient);
    defer bench.deinit();

    try bench.call();

    const what, _ = try bench.outcome();

    try testing.expectEqual(@as(u16, 302), what.refused.status);
}

test "a call that waits in a read is canceled at once, and leaves nothing" {
    var bench: Bench = undefined;

    try bench.start(&.{.stall}, "secret", Bench.patient);
    defer bench.deinit();

    try bench.call();

    const arrival = try bench.inbox.take();

    try testing.expectEqualStrings("data: one\n\n", arrival.call.what.chunk);

    bench.inbox.free(arrival);

    const before: Io.Timestamp = .now(testing.io, clock);

    bench.http.cancel(Bench.generation);
    bench.http.cancel(Bench.generation);

    try testing.expect(before.untilNow(testing.io, clock).toMilliseconds() < 1000);
    try testing.expectEqual(@as(usize, 0), bench.http.tasks.count());
}

test "a provider that stays silent ends its call as unavailable" {
    for ([_]Peer.Behavior{ .silent, .stall }) |behavior| {
        var bench: Bench = undefined;

        try bench.start(&.{behavior}, "secret", .{ .silence = .fromMilliseconds(150) });
        defer bench.deinit();

        try bench.call();

        const what, _ = try bench.outcome();

        try testing.expectEqual(Category.unavailable, what.failed);
    }
}

test "an answer that is cut, and a provider that is not there, fail the call" {
    var bench: Bench = undefined;

    try bench.start(&.{.cut}, "secret", Bench.patient);
    defer bench.deinit();

    try bench.call();

    const cut, const text = try bench.outcome();

    try testing.expectEqualStrings("data: one\n\n", text);
    try testing.expectEqual(Category.unavailable, cut.failed);

    // The peer goes away, and the next call finds nobody at its address.
    bench.http.cancel(Bench.generation);
    bench.peer.stop();
    bench.peer.listener.socket.close(testing.io);

    try bench.call();

    const absent, _ = try bench.outcome();

    try testing.expectEqual(Category.unavailable, absent.failed);

    // The bench closes the listener again, so it gets one to close.
    const loopback: Io.net.IpAddress = try .parseIp4("127.0.0.1", 0);

    bench.peer.listener = try loopback.listen(testing.io, .{});
}

test "a call that failed leaves the next one a connection of its own" {
    var bench: Bench = undefined;

    try bench.start(&.{ .drop, .stream }, "secret", Bench.patient);
    defer bench.deinit();

    // A body too long for the buffers between the two, so that the peer
    // goes away while the call still sends it.
    const long = try testing.allocator.alloc(u8, 16 << 20);
    defer testing.allocator.free(long);

    @memset(long, 'x');

    var asked = Bench.asked;

    asked.body = long;

    try bench.http.start(&bench.inbox, Bench.generation, asked);

    const dropped, _ = try bench.outcome();

    try testing.expectEqual(Category.unavailable, dropped.failed);

    bench.http.cancel(Bench.generation);

    // A connection that the failed call left behind would fail this one.
    try bench.call();

    const what, const text = try bench.outcome();

    try testing.expectEqual(.ended, std.meta.activeTag(what));
    try testing.expectEqualStrings("data: one\n\ndata: two\n\n", text);
}

test "a fault of a call is told by its kind" {
    try testing.expectEqual(Category.internal, category(error.OutOfMemory));
    try testing.expectEqual(Category.internal, category(error.CertificateBundleLoadFailure));
    try testing.expectEqual(Category.invalid_response, category(error.HttpHeadersInvalid));
    try testing.expectEqual(Category.unavailable, category(error.HttpChunkTruncated));
    try testing.expectEqual(Category.unavailable, category(error.TlsInitializationFailed));
    try testing.expectEqual(Category.unavailable, category(error.ConnectionRefused));
    try testing.expectEqual(Category.unavailable, category(error.ReadFailed));
}
