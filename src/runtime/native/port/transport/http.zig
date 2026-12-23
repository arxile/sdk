// SPDX-License-Identifier: MPL-2.0

//! A transport that calls a provider over HTTP. Each call is a task that
//! sends the request and hands the answer to the inbox as it arrives, and
//! beside it a keeper, which reports the call when the provider stays
//! silent and frees it once the host has ended it.

const std = @import("std");
const effects = @import("effects");
const protocol = @import("protocol");

const inbox_zig = @import("../inbox.zig");

const Allocator = std.mem.Allocator;
const Call = inbox_zig.Call;
const Category = effects.Category;
const GenerationId = protocol.id.GenerationId;
const HostName = std.Io.net.HostName;
const Inbox = inbox_zig.Inbox;
const Io = std.Io;

/// What a call names its client as. The default of the standard client
/// names the toolchain and its version.
const client_name = "arxile";

/// How a call asks for the body of its answer: as it is, since nothing here
/// decompresses one.
const encoding: std.http.ContentEncoding = .identity;

/// The bytes of an answer that one read may bring.
const transfer_len: usize = 16 << 10;

/// Time that stands still while the machine sleeps, so that a sleep is no
/// silence of the provider.
const clock: Io.Clock = .awake;

/// Where the calls go.
pub const Endpoint = struct {
    /// The address that the path of a call follows, without a final slash.
    address: []const u8,
    /// The key of the connection; null for an endpoint that asks for none.
    key: ?[]const u8,
    /// How the key travels where the endpoint takes it otherwise than the
    /// API of the format has it; null where it does not.
    travels: ?effects.format.Call.Key,

    pub const Error = error{
        /// The text is no address of an endpoint.
        InvalidAddress,
        /// The key would travel in what is no header.
        InvalidHeader,
        /// The key holds a byte that no header carries, such as the end
        /// of a line that a variable of the environment was set with.
        InvalidKey,
        /// The address is plain HTTP to another machine, which would show
        /// the key and the conversation to everyone between the two.
        PlainAddress,
    };

    /// `address`, `key`, and the texts of `travels` outlive the endpoint.
    pub fn init(address: []const u8, key: ?[]const u8, travels: ?effects.format.Call.Key) Error!Endpoint {
        if (travels) |how| {
            if (!free(how.header) or !valued(how.prefix)) return error.InvalidHeader;
        }

        // A key travels as the value of a header, where the end of a line
        // would begin a header of its own.
        if (!graphical(key orelse "")) return error.InvalidKey;

        const trimmed = std.mem.trimEnd(u8, address, "/");

        // The parser lets the end of a line through, which would end the
        // line of the request as well.
        if (!graphical(trimmed)) return error.InvalidAddress;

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

        return .{ .address = trimmed, .key = key, .travels = travels };
    }

    /// How the key travels with a call: as the endpoint has it, or else as
    /// the format does. Null where the endpoint has no key and where the
    /// call carries none.
    fn carrier(endpoint: Endpoint, call: effects.format.Call) ?effects.format.Call.Key {
        if (endpoint.key == null) return null;

        const written = call.key orelse return null;

        return endpoint.travels orelse written;
    }

    /// Whether a host is this machine. The name of a host holds no address
    /// of the sixth version, which an address writes in brackets.
    fn local(host: []const u8) bool {
        const address = Io.net.Ip4Address.parse(host, 0) catch return std.ascii.eqlIgnoreCase(host, "localhost");

        return address.bytes[0] == 127;
    }
};

/// Whether a call stays with its endpoint, where `key` is how the key
/// travels with it. The address of the endpoint was checked without the
/// path that a format writes after it. A path that begins with anything
/// but a slash would go on in the name of the host, which then receives
/// the key, and one that climbs would leave the path of the address. The
/// end of a line in the path or in a header would begin a header that
/// nobody checked.
fn sound(call: effects.format.Call, key: ?effects.format.Call.Key) bool {
    if (call.path.len != 0 and call.path[0] != '/') return false;

    if (!graphical(call.path) or climbs(call.path)) return false;

    for (call.headers) |header| {
        if (!free(header.name) or !valued(header.value)) return false;

        if (key) |travels| {
            if (std.ascii.eqlIgnoreCase(header.name, travels.header)) return false;
        }
    }

    const travels = key orelse return true;

    return free(travels.header) and valued(travels.prefix);
}

fn graphical(text: []const u8) bool {
    for (text) |byte| {
        if (!std.ascii.isGraphical(byte)) return false;
    }

    return true;
}

/// The segments of a path that lead nowhere or to the one above: one dot
/// or two, each written as it is or as its code, which a server may read
/// alike.
const dots: std.StaticStringMapWithEql(void, std.static_string_map.eqlAsciiIgnoreCase) = .initComptime(.{
    .{"."}, .{"%2e"}, .{".."}, .{".%2e"}, .{"%2e."}, .{"%2e%2e"},
});

fn climbs(target: []const u8) bool {
    const path, _ = std.mem.cutScalar(u8, target, '?') orelse .{ target, "" };

    var segments = std.mem.splitScalar(u8, path, '/');

    while (segments.next()) |segment| {
        if (dots.has(segment)) return true;
    }

    return false;
}

/// The headers that say where a request goes and where it ends, or what
/// its connection does. They are the transport's own to write, and a
/// second one may be the one that a server between the two believes.
const reserved: std.StaticStringMapWithEql(void, std.static_string_map.eqlAsciiIgnoreCase) = .initComptime(.{
    .{"accept-encoding"},
    .{"connection"},
    .{"content-length"},
    .{"expect"},
    .{"host"},
    .{"keep-alive"},
    .{"proxy-authorization"},
    .{"proxy-connection"},
    .{"te"},
    .{"trailer"},
    .{"transfer-encoding"},
    .{"upgrade"},
    .{"user-agent"},
});

/// Whether a text is the name of a header (RFC 9110, section 5.6.2) that
/// is not the transport's own.
fn free(text: []const u8) bool {
    for (text) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and std.mem.findScalar(u8, "!#$%&'*+-.^_`|~", byte) == null) return false;
    }

    return text.len != 0 and !reserved.has(text);
}

/// Whether a text can be the value of a header, or a part of one.
fn valued(text: []const u8) bool {
    for (text) |byte| {
        if (!std.ascii.isPrint(byte) and byte != '\t') return false;
    }

    return true;
}

/// The bounds of what a call takes. The host sets them.
pub const Limits = struct {
    /// How long a provider may stay silent before its call ends as
    /// unavailable: from the start of a call to its answer, and between
    /// two reads of the answer.
    silence: Io.Duration = .fromSeconds(120),
    /// The bytes read of an answer that is no success.
    refusal_len: usize = 64 << 10,
    /// The calls that may live at once. A call that the host ended lives
    /// on until its task returns, which a lookup of its host delays, so
    /// the bound holds such calls and their threads as well: two to a
    /// call, beside what the lookup of a host takes. A call beyond the
    /// bound does not begin.
    calls: u32 = 16,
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
    /// The keepers of the calls. A keeper returns by itself after the
    /// host ended its call, and a group asks no one to wait for that.
    keepers: Io.Group = .init,
    /// The calls whose memory lives, those that the host ended included.
    live: std.atomic.Value(u32) = .init(0),

    pub const StartError = Allocator.Error || Io.ConcurrentError || error{
        /// The call would leave the endpoint, or is no HTTP.
        InvalidCall,
        /// As many calls live as the host allows.
        TooManyCalls,
    };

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

    /// Waits for every task to return, since the tasks point to the
    /// transport and to the inbox. A call that still looks its host up
    /// returns when the resolver of the system answers, and the standard
    /// library has no way to leave a task behind.
    pub fn deinit(http: *Http) void {
        for (http.tasks.values()) |task| task.end();

        http.tasks.deinit(http.gpa);
        http.keepers.cancel(http.io);

        std.debug.assert(http.live.load(.acquire) == 0);

        http.client.deinit();
    }

    /// Begins a call, whose reports go to `inbox`. The transport stays
    /// where it is from the first call on, because the tasks point to it.
    pub fn start(
        http: *Http,
        inbox: *Inbox,
        generation: GenerationId,
        call: effects.format.Call,
    ) StartError!void {
        if (!sound(call, http.endpoint.carrier(call))) return error.InvalidCall;

        if (http.live.load(.acquire) >= http.limits.calls) return error.TooManyCalls;

        try http.tasks.ensureUnusedCapacity(http.gpa, 1);

        const task = try Task.create(http, inbox, generation, call);

        http.keepers.concurrent(http.io, Task.keep, .{task}) catch |err| {
            task.destroy();

            return err;
        };

        // The keeper reads this only after the call was ended, so it is
        // written before anything ends the call.
        task.calling = http.io.concurrent(Task.run, .{task}) catch |err| {
            task.end();

            return err;
        };

        http.tasks.putAssumeCapacityNoClobber(generation, task);
    }

    /// Ends a call, and never waits for it. A call that has ended is
    /// passed over. A report that was on its way may still arrive, and the
    /// host passes it over by the generation it names.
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
    /// When the provider was last heard, in milliseconds of `clock`.
    heard: std.atomic.Value(i64),
    /// The task that carries the call; none until one is started. After
    /// the start of the call only the keeper touches it.
    calling: Io.Future(void) = .{ .any_future = null, .result = {} },
    /// Set once by the host, when it ends the call. It stops the task that
    /// carries the call, and wakes the keeper to cancel it.
    ended: inbox_zig.Stop = .unset,
    /// The host and the keeper each hold the call, and the one that lets
    /// go of it last frees it.
    holders: std.atomic.Value(u8) = .init(2),

    fn create(http: *Http, inbox: *Inbox, generation: GenerationId, call: effects.format.Call) Allocator.Error!*Task {
        const task = try http.gpa.create(Task);
        errdefer http.gpa.destroy(task);

        var arena: std.heap.ArenaAllocator = .init(http.gpa);
        errdefer arena.deinit();

        const allocator = arena.allocator();
        const key: ?effects.format.Call.Key = http.endpoint.carrier(call);
        const headers = try allocator.alloc(std.http.Header, call.headers.len + @intFromBool(key != null));

        for (call.headers, headers[0..call.headers.len]) |header, *copy| {
            copy.* = .{ .name = try allocator.dupe(u8, header.name), .value = try allocator.dupe(u8, header.value) };
        }

        // Nothing fails between the copy of the key and the word to wipe it.
        const secret: []u8 = if (key) |travels| secret: {
            const name = try allocator.dupe(u8, travels.header);
            const value = try std.mem.concat(allocator, u8, &.{ travels.prefix, http.endpoint.key.? });

            headers[call.headers.len] = .{ .name = name, .value = value };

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

        _ = http.live.fetchAdd(1, .monotonic);

        return task;
    }

    /// Frees a call that no task reads any more.
    fn destroy(task: *Task) void {
        const http = task.http;

        std.crypto.secureZero(u8, task.secret);

        task.arena.deinit();
        http.gpa.destroy(task);

        // Last, so that a count of zero means no memory of a call remains.
        _ = http.live.fetchSub(1, .release);
    }

    fn release(task: *Task) void {
        if (task.holders.fetchSub(1, .acq_rel) == 1) task.destroy();
    }

    /// Ends the call for the host, whose thread never waits here: the
    /// keeper ends the task of the call and frees it.
    fn end(task: *Task) void {
        task.ended.set(task.http.io);
        task.release();
    }

    fn now(io: Io) i64 {
        return Io.Timestamp.now(io, clock).toMilliseconds();
    }

    fn hear(task: *Task) void {
        task.heard.store(now(task.http.io), .release);
    }

    fn post(task: *Task, what: Call.What) Io.Cancelable!void {
        return task.inbox.post(&task.ended, .{ .call = .{ .generation = task.generation, .what = what } });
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
                .accept_encoding = .{ .override = @tagName(encoding) },
            },
            // The standard client never sends the headers it calls
            // privileged, so the key travels with the others.
            .extra_headers = task.headers,
        });
        defer request.deinit();

        // A call that the host ended while it connected sends nothing: a
        // lookup hears no cancelation, and the key and the conversation
        // would leave after the user took the request back.
        if (task.ended.isSet()) return error.Canceled;

        task.hear();

        try request.sendBodyComplete(task.body);

        var response = try request.receiveHead(&.{});

        task.hear();

        const status: u16 = @backingInt(response.head.status);
        const success = response.head.status.class() == .success;

        if (response.head.content_encoding != encoding) return .{ .failed = .invalid_response };

        var transfer: [transfer_len]u8 = undefined;
        const reader = response.reader(&transfer);

        if (!success) {
            const body = reader.readAllocShort(gpa, http.limits.refusal_len) catch |err| switch (err) {
                error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
                else => |other| return other,
            };

            return .{ .refused = .{ .status = status, .body = body } };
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

    /// Watches the call until the host ends it, then ends its task and
    /// lets go of the call. The wait for the task is the one that a lookup
    /// of a host can hold for as long as the resolver of the system takes,
    /// which is why it is here and not on the thread of the host.
    fn keep(task: *Task) void {
        const io = task.http.io;

        task.watch();

        // The host ends every call, one that reported its own end as well.
        // A report of silence that nobody takes holds the keeper before
        // this, until the host takes it or the transport ends.
        task.ended.waitUncancelable(io);
        task.calling.cancel(io);
        task.release();
    }

    /// Reports the call as unavailable once the provider was silent for
    /// as long as the host allows, or it would hold its chat busy for
    /// good. Returns when the host ended the call first.
    fn watch(task: *Task) void {
        const io = task.http.io;
        const limit = task.http.limits.silence.toMilliseconds();

        while (true) {
            const quiet = now(io) - task.heard.load(.acquire);

            if (quiet >= limit) break;

            // A deadline, since a wait that wakes for nothing would begin
            // a duration anew.
            const until: Io.Clock.Timestamp = .fromNow(io, .{ .raw = .fromMilliseconds(limit - quiet), .clock = clock });

            task.ended.waitTimeout(io, .{ .deadline = until }) catch |err| switch (err) {
                error.Timeout => continue,
                // The transport ends, and has ended the call before.
                error.Canceled => return,
            };

            return;
        }

        task.post(.{ .failed = .unavailable }) catch {};
    }
};

/// What a call can fail with. A set of its own, and not any error, keeps a
/// name that the standard library drops from compiling below.
const Fault = @typeInfo(@typeInfo(@TypeOf(Task.carry)).@"fn".return_type.?).error_union.error_set;

/// The kind of the fault behind a call that did not come to an answer.
fn category(fault: Fault) Category {
    return switch (fault) {
        // The core could not make the call.
        error.CertificateBundleLoadFailure,
        error.InvalidHostName,
        error.OutOfMemory,
        error.UnsupportedUriScheme,
        error.UriMissingHost,
        => .internal,
        // The provider answered with what is no HTTP.
        error.HttpChunkInvalid,
        error.HttpContentEncodingUnsupported,
        error.HttpHeadersInvalid,
        error.HttpHeadersOversize,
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

    for (valid) |address| _ = try Endpoint.init(address, null, null);

    const invalid = [_][]const u8{
        "",
        "api.example.com",
        "ftp://example.com",
        "https://",
        "https://example.com?key=1",
        "https://example.com/#top",
        "https://user:word@example.com",
        "https://example.com/v1\r\nx-other: 1",
        "https://example.com/v 1",
    };

    for (invalid) |address| try testing.expectError(error.InvalidAddress, Endpoint.init(address, null, null));

    const plain = [_][]const u8{
        "http://api.example.com",
        "http://192.168.1.10:8080",
        "http://128.0.0.1",
        "http://localhost.example.com",
    };

    for (plain) |address| try testing.expectError(error.PlainAddress, Endpoint.init(address, null, null));

    const keys = [_][]const u8{ "sk-1\r\n", "sk-1\n", "sk 1", "sk-\x00", "sk-\xff", "sk-1\r\nx-other: 1" };

    for (keys) |key| try testing.expectError(error.InvalidKey, Endpoint.init("https://api.example.com", key, null));

    _ = try Endpoint.init("https://api.example.com", "sk-A_b.9+/=~", null);

    try testing.expectEqualStrings("https://api.example.com/v1", (try Endpoint.init("https://api.example.com/v1//", null, null)).address);
}

const Peer = @import("peer.zig").Peer;
const extensions = @import("extensions");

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

    /// Longer than it takes to end a call, and shorter than any wait that
    /// a test must not sit out.
    const at_once: Io.Duration = .fromSeconds(1);

    /// The tasks point to the bench, so it is set up where it stays.
    fn start(bench: *Bench, behaviors: []const Peer.Behavior, key: ?[]const u8, limits: Limits) !void {
        return bench.startOn(testing.io, behaviors, key, limits);
    }

    /// As `start`, with the transport on an `Io` of the test's making.
    fn startOn(bench: *Bench, io: Io, behaviors: []const Peer.Behavior, key: ?[]const u8, limits: Limits) !void {
        try bench.peer.start(testing.io, behaviors);
        errdefer bench.peer.deinit();

        bench.inbox = .{ .gpa = testing.allocator, .io = testing.io };
        bench.http = .init(testing.allocator, io, try .init(bench.peer.address, key, null), limits);
        bench.arena = .init(testing.allocator);
    }

    fn deinit(bench: *Bench) void {
        bench.http.deinit();
        bench.peer.deinit();
        bench.arena.deinit();
    }

    /// Waits until the transport has freed every call that the host
    /// ended, which a keeper does beside the thread of the test.
    fn settled(bench: *Bench) !void {
        const began: Io.Timestamp = .now(testing.io, clock);

        while (bench.http.live.load(.acquire) != 0) {
            try testing.expect(began.untilNow(testing.io, clock).toMilliseconds() < 5000);
            try testing.io.sleep(.fromMilliseconds(1), clock);
        }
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

            try testing.expectEqual(generation, arrival.call.generation);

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

    try testing.expectEqual(.ended, what);
    try testing.expectEqualStrings(Peer.one ++ Peer.two, text);

    bench.peer.stop();

    const seen = bench.peer.seen;

    try testing.expectEqualStrings(Bench.asked.path, seen.target);
    try testing.expectEqualStrings(Bench.asked.body, seen.body);
    try testing.expectEqualStrings("key secret", seen.key.?);
    try testing.expectEqualStrings(client_name, seen.agent.?);
    try testing.expectEqualStrings("application/json", seen.content_type.?);
    try testing.expectEqualStrings("identity", seen.accept_encoding.?);
}

test "a call that would leave its endpoint, or that is no HTTP, does not begin" {
    var bench: Bench = undefined;

    try bench.start(&.{}, "secret", Bench.patient);
    defer bench.deinit();

    const calls = [_]effects.format.Call{
        .{ .path = ".example.org/v1", .body = "" },
        .{ .path = "@example.org/v1", .body = "" },
        .{ .path = ":81/v1", .body = "" },
        .{ .path = "?v1", .body = "" },
        .{ .path = "/v1\r\nx-other: 1", .body = "" },
        .{ .path = "/v 1", .body = "" },
        .{ .headers = &.{.{ .name = "x-one", .value = "1\r\nx-other: 1" }}, .body = "" },
        .{ .headers = &.{.{ .name = "x-one: 1\r\nx-other", .value = "1" }}, .body = "" },
        .{ .headers = &.{.{ .name = "", .value = "1" }}, .body = "" },
        .{ .key = .{ .header = "x one" }, .body = "" },
        .{ .key = .{ .header = "x-one", .prefix = "\n" }, .body = "" },
        // A path that climbs out of the one of the address.
        .{ .path = "/../other", .body = "" },
        .{ .path = "/v1/%2E%2e", .body = "" },
        .{ .path = "/v1/.?a=b", .body = "" },
        // What says where a request goes and where it ends.
        .{ .headers = &.{.{ .name = "Host", .value = "example.org" }}, .body = "" },
        .{ .headers = &.{.{ .name = "content-length", .value = "3" }}, .body = "" },
        .{ .headers = &.{.{ .name = "Transfer-Encoding", .value = "chunked" }}, .body = "" },
        .{ .key = .{ .header = "host" }, .body = "" },
        // The name under which the key travels, a second time.
        .{ .headers = &.{.{ .name = "X-Key", .value = "1" }}, .key = .{ .header = "x-key" }, .body = "" },
    };

    for (calls) |call| {
        try testing.expectError(error.InvalidCall, bench.http.start(&bench.inbox, Bench.generation, call));
    }

    try testing.expectEqual(0, bench.http.live.load(.acquire));
    try testing.expect(sound(Bench.asked, Bench.asked.key));
    try testing.expect(sound(.{ .body = "" }, null));

    // Dots that name something are no way up.
    for ([_][]const u8{ "/v1/...", "/v1/a..b", "/..a", "/models/..:stream?alt=sse", "/v1/?a=/../b" }) |path| {
        try testing.expect(sound(.{ .path = path, .body = "" }, null));
    }
}

test "a call of every format that ships is one that may begin" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const speaker: effects.ParticipantId = .{ .bytes = @splat(1) };

    for (std.enums.values(extensions.Dialect)) |dialect| {
        errdefer std.debug.print("the call of `{t}` would not begin\n", .{dialect});

        const call = try dialect.format().encode(arena.allocator(), .{ .model = "../a model\r\n" }, .{
            .generation = Bench.generation,
            .speaker = speaker,
            .reply = 1,
            .transcript = &.{},
        });

        try testing.expect(sound(call, call.key));
    }
}

test "an endpoint that says how its key travels is sent it so, and not as the format has it" {
    var bench: Bench = undefined;

    try bench.start(&.{.stream}, "secret", Bench.patient);
    defer bench.deinit();

    bench.http.endpoint = try .init(bench.peer.address, "secret", .{ .header = "authorization", .prefix = "Bearer " });

    try bench.call();

    _ = try bench.outcome();

    bench.peer.stop();

    try testing.expectEqualStrings("Bearer secret", bench.peer.seen.authorization.?);
    try testing.expectEqual(null, bench.peer.seen.key);

    // A call that carries no key is sent none, however one would travel.
    try testing.expectEqual(null, bench.http.endpoint.carrier(.{ .body = "" }));

    const invalid = [_]effects.format.Call.Key{
        .{ .header = "" },
        .{ .header = "x one" },
        .{ .header = "Host" },
        .{ .header = "x", .prefix = "\r\n" },
    };

    for (invalid) |travels| {
        try testing.expectError(error.InvalidHeader, Endpoint.init("https://api.example.com", "secret", travels));
    }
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

test "a call that finds no memory leaves no copy of its key" {
    const letters: [256]u8 = @splat('k');

    // In one of the lengths the key fills what the arena holds, and what is
    // copied after it asks for more.
    for (8..letters.len) |len| {
        for (0..8) |enough| {
            errdefer std.debug.print("a key of {d} bytes, {d} allocations\n", .{ len, enough });

            var memory: [1 << 12]u8 = @splat(0);
            var fixed: std.heap.FixedBufferAllocator = .init(&memory);
            var failing: testing.FailingAllocator = .init(fixed.allocator(), .{ .fail_index = enough, .resize_fail_index = 0 });

            var inbox: Inbox = .{ .gpa = testing.allocator, .io = testing.io };
            var http: Http = .init(failing.allocator(), testing.io, try .init("http://127.0.0.1:9", letters[0..len], null), .{});
            defer http.deinit();

            if (Task.create(&http, &inbox, Bench.generation, Bench.asked)) |task| task.destroy() else |_| {}

            try testing.expectEqual(null, std.mem.find(u8, &memory, letters[0..len]));
        }
    }
}

test "an answer that is no success is handed over with its status and its body" {
    var bench: Bench = undefined;

    try bench.start(&.{.refuse}, "secret", Bench.patient);
    defer bench.deinit();

    try bench.call();

    const what, const text = try bench.outcome();

    try testing.expectEqual(429, what.refused.status);
    try testing.expectEqualStrings(Peer.refusal, what.refused.body);
    try testing.expectEqualStrings("", text);
}

test "a redirect is handed over and not followed" {
    var bench: Bench = undefined;

    try bench.start(&.{.redirect}, "secret", Bench.patient);
    defer bench.deinit();

    try bench.call();

    const what, _ = try bench.outcome();

    try testing.expectEqual(302, what.refused.status);
}

test "a call that waits in a read is canceled at once, and leaves nothing" {
    var bench: Bench = undefined;

    try bench.start(&.{.stall}, "secret", Bench.patient);
    defer bench.deinit();

    try bench.call();

    const arrival = try bench.inbox.take();

    try testing.expectEqualStrings(Peer.one, arrival.call.what.chunk);

    bench.inbox.free(arrival);

    const before: Io.Timestamp = .now(testing.io, clock);

    bench.http.cancel(Bench.generation);
    bench.http.cancel(Bench.generation);

    try testing.expect(before.untilNow(testing.io, clock).toMilliseconds() < Bench.at_once.toMilliseconds());
    try testing.expectEqual(0, bench.http.tasks.count());

    try bench.settled();
}

test "a call that waits to hand over a chunk is canceled, and the chunk is freed" {
    var bench: Bench = undefined;

    try bench.start(&.{.stream}, "secret", Bench.patient);
    defer bench.deinit();

    try bench.call();

    // Nobody takes what the call brings, so it comes to wait with a chunk.
    // The pause only makes that likely: a call that is ended sooner, while
    // it still connects, must leave nothing as well.
    try testing.io.sleep(.fromMilliseconds(50), clock);

    bench.http.cancel(Bench.generation);

    try bench.settled();
}

/// An `Io` whose lookup of a host waits until the test lets it go, as the
/// resolver of a system does while no network answers. A canceled task
/// stays in that wait. Everything else is the `Io` of the tests.
const Stuck = struct {
    var vtable: Io.VTable = undefined;
    var entered: Io.Event = .unset;
    var released: Io.Event = .unset;

    /// No lookup of an earlier test waits any more when this is called.
    fn io() Io {
        vtable = testing.io.vtable.*;
        vtable.netLookup = lookup;

        entered.reset();
        released.reset();

        return .{ .userdata = testing.io.userdata, .vtable = &vtable };
    }

    fn lookup(
        userdata: ?*anyopaque,
        host: HostName,
        resolved: *Io.Queue(HostName.LookupResult),
        options: HostName.LookupOptions,
    ) HostName.LookupError!void {
        entered.set(testing.io);
        released.waitUncancelable(testing.io);

        return testing.io.vtable.netLookup(userdata, host, resolved, options);
    }

    /// Lets the lookup go after a while, so that a test whose transport
    /// waits for it fails by its clock and does not hang.
    fn release(after: Io.Duration) void {
        testing.io.sleep(after, clock) catch {};

        released.set(testing.io);
    }
};

test "a call that still looks its host up is ended at once, and freed when the lookup returns" {
    const io = testing.io;

    var bench: Bench = undefined;

    // The ended call may still connect once its lookup returns, before its
    // task hears of the end, and that connection takes an answer too.
    try bench.startOn(Stuck.io(), &.{ .stream, .stream }, "secret", .{ .silence = Bench.patient.silence, .calls = 1 });
    defer bench.deinit();

    var rescue = try io.concurrent(Stuck.release, .{Io.Duration.fromMilliseconds(2 * Bench.at_once.toMilliseconds())});
    defer rescue.cancel(io);

    try bench.call();
    try Stuck.entered.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(1), .clock = clock } });

    const before: Io.Timestamp = .now(io, clock);

    bench.http.cancel(Bench.generation);

    try testing.expect(before.untilNow(io, clock).toMilliseconds() < Bench.at_once.toMilliseconds());
    try testing.expectEqual(0, bench.http.tasks.count());

    // The call lives while its lookup does, and the bound counts it.
    try testing.expectEqual(1, bench.http.live.load(.acquire));
    try testing.expectError(error.TooManyCalls, bench.call());

    Stuck.released.set(io);

    try bench.settled();
    try bench.call();

    const what, _ = try bench.outcome();

    try testing.expectEqual(.ended, what);
}

test "the transport waits at its end for a call that still looks its host up" {
    const io = testing.io;
    const wait: Io.Duration = .fromMilliseconds(100);

    var bench: Bench = undefined;

    try bench.startOn(Stuck.io(), &.{.stream}, "secret", Bench.patient);

    // A test that fails before the end of the transport lets the lookup
    // go, or that end would wait for it for good.
    var ended = false;
    defer if (!ended) {
        Stuck.released.set(io);
        bench.deinit();
    };

    try bench.call();
    try Stuck.entered.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(1), .clock = clock } });

    const before: Io.Timestamp = .now(io, clock);

    var letting = try io.concurrent(Stuck.release, .{wait});
    defer letting.cancel(io);

    bench.deinit();
    ended = true;

    try testing.expect(before.untilNow(io, clock).toMilliseconds() >= wait.toMilliseconds());
}

test "a provider that stays silent ends its call as unavailable" {
    for ([_]Peer.Behavior{ .silent, .stall }) |behavior| {
        var bench: Bench = undefined;

        try bench.start(&.{behavior}, "secret", .{ .silence = .fromMilliseconds(150) });
        defer bench.deinit();

        try bench.call();

        const what, _ = try bench.outcome();

        try testing.expectEqual(.unavailable, what.failed);
    }
}

test "an answer that is cut, and a provider that is not there, fail the call" {
    var bench: Bench = undefined;

    try bench.start(&.{.cut}, "secret", Bench.patient);
    defer bench.deinit();

    try bench.call();

    const cut, const text = try bench.outcome();

    try testing.expectEqualStrings(Peer.one, text);
    try testing.expectEqual(.unavailable, cut.failed);

    // The peer goes away, and the next call finds nobody at its address.
    bench.http.cancel(Bench.generation);
    bench.peer.stop();
    bench.peer.listener.socket.close(testing.io);

    try bench.call();

    const absent, _ = try bench.outcome();

    try testing.expectEqual(.unavailable, absent.failed);

    // The bench closes the listener again, so it gets one to close.
    const loopback: Io.net.IpAddress = .{ .ip4 = .loopback(0) };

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

    try testing.expectEqual(.unavailable, dropped.failed);

    bench.http.cancel(Bench.generation);

    // A connection that the failed call left behind would fail this one.
    try bench.call();

    const what, const text = try bench.outcome();

    try testing.expectEqual(.ended, what);
    try testing.expectEqualStrings(Peer.one ++ Peer.two, text);
}

test "a fault of a call is told by its kind" {
    try testing.expectEqual(.internal, category(error.OutOfMemory));
    try testing.expectEqual(.internal, category(error.CertificateBundleLoadFailure));
    try testing.expectEqual(.invalid_response, category(error.HttpHeadersInvalid));
    try testing.expectEqual(.unavailable, category(error.HttpChunkTruncated));
    try testing.expectEqual(.unavailable, category(error.TlsInitializationFailed));
    try testing.expectEqual(.unavailable, category(error.ConnectionRefused));
    try testing.expectEqual(.unavailable, category(error.ReadFailed));
}
