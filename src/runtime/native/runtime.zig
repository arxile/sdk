// SPDX-License-Identifier: MPL-2.0

//! The native runtime layer. It feeds the kernel what the clients send and
//! what the transport brings, and carries out what each step yields: the
//! storage takes the changes first, the clients hear of them after, and
//! the effects run last.
//!
//! It steps the kernel on one thread, the one of its host, and waits there
//! only for a task that it ends. What the tasks beside that thread bring, the messages of a
//! client and the answers of a provider, reaches it through the inbox, and
//! the host hands each arrival over as it takes it.

const std = @import("std");
const protocol = @import("protocol");
const effects = @import("effects");
const extensions = @import("extensions");
const kernel_zig = @import("kernel");

const inbox_zig = @import("port/inbox.zig");
const transport_zig = @import("port/transport.zig");
const Clock = @import("port/clock.zig").Clock;
const Entropy = @import("port/entropy.zig").Entropy;
const Memory = @import("port/storage.zig").Memory;

const Allocator = std.mem.Allocator;
const Category = protocol.event.Body.GenerationFailed.Category;
const ConnectionId = kernel_zig.ConnectionId;
const Failure = protocol.failure.Failure;
const GenerationId = protocol.id.GenerationId;
const Input = kernel_zig.Input;
const Output = kernel_zig.Output;
const Role = protocol.model.Role;
const Writer = std.Io.Writer;
const wire = protocol.wire;

/// The bounds of what the runtime layer takes from outside, beside those
/// of the kernel. The host sets them for the memory it has.
pub const Options = struct {
    limits: kernel_zig.Limits = .{},
    /// The bytes of one message of a client.
    line_len: usize = 4 << 20,
    /// The bytes of an answer that do not yet form an item.
    pending_len: usize = 1 << 20,
};

/// What the runtime layer reaches the outside through. It owns them.
pub const Ports = struct {
    clock: Clock,
    entropy: Entropy,
    storage: Memory,
    transport: transport_zig.Transport,
};

/// The wire format the calls are written in, and what a call takes from
/// the connection it is made over. A host sets both at its start, until a
/// chat binds its own.
pub const Provider = struct {
    format: effects.format.Format = extensions.scripted.format,
    target: effects.format.Target = .{},
};

/// The wire formats that ship, by the names a host chooses among.
pub const Dialect = enum {
    scripted,
    anthropic,
    chat_completions,
    responses,
    google,

    pub fn format(dialect: Dialect) effects.format.Format {
        return switch (dialect) {
            .scripted => extensions.scripted.format,
            .anthropic => extensions.anthropic.format,
            .chat_completions => extensions.chat_completions.format,
            .responses => extensions.responses.format,
            .google => extensions.google.format,
        };
    }
};

/// A failure that leaves a step half carried out: the storage did not take
/// its changes, or memory ran out where not even the end of a generation
/// could be told. The state of the kernel is whole, but the storage or the
/// clients no longer agree with it, so the host stops the runtime layer.
pub const Error = Memory.Error;

/// What the step arena keeps between steps, so that one large command does
/// not hold its memory for good.
const retained_len = 1 << 20;

const Sink = struct {
    writer: *Writer,
    /// Set when a write failed. The client is gone, and the connection
    /// closes before the call of the host in hand returns.
    broken: bool = false,

    fn send(sink: *Sink, message: Message) void {
        if (sink.broken) return;

        message.write(sink.writer) catch {
            sink.broken = true;
        };
    }
};

/// One line to a client.
const Message = union(enum) {
    event: protocol.event.Event,
    reply: struct { id: wire.RequestId, accepted: protocol.command.Reply },
    /// The id is null when the request was too malformed to have one.
    failure: struct { id: ?wire.RequestId, refused: Failure },

    fn write(message: Message, writer: *Writer) Writer.Error!void {
        switch (message) {
            .event => |event| try wire.encodeEvent(writer, event),
            .reply => |reply| try wire.encodeReply(writer, reply.id, reply.accepted),
            .failure => |failure| try wire.encodeFailure(writer, failure.id, failure.refused),
        }

        try writer.writeByte('\n');
    }
};

/// A call to a provider that is in progress.
const Call = struct {
    /// What the call carries of its answer from chunk to chunk.
    stream: effects.format.Stream = .{},
};

/// The command a step answers.
const Asked = struct {
    connection: ConnectionId,
    id: wire.RequestId,
};

pub const Runtime = struct {
    gpa: Allocator,
    options: Options,
    ports: Ports,
    /// The kernel counts with the measure of the format that carries the
    /// calls, so the two are set together.
    provider: Provider,
    kernel: kernel_zig.Kernel,
    /// Where the tasks beside the thread of the host hand over what they
    /// bring. The runtime layer stays where it is once a task points here.
    inbox: inbox_zig.Inbox,
    /// Holds what one step of the kernel yields, until the next step.
    step_arena: std.heap.ArenaAllocator,
    /// Holds what one message or one chunk of an answer decodes into.
    scratch: std.heap.ArenaAllocator,
    sinks: std.array_hash_map.Auto(ConnectionId, Sink) = .empty,
    calls: std.array_hash_map.Auto(GenerationId, Call) = .empty,
    /// The number the last connection took.
    last_connection: u32 = 0,

    /// `gpa` is used from the tasks of the transport as well, so it is
    /// safe to use from several threads when the transport has tasks.
    pub fn init(gpa: Allocator, io: std.Io, options: Options, ports: Ports, provider: Provider) Runtime {
        return .{
            .gpa = gpa,
            .options = options,
            .ports = ports,
            .provider = provider,
            .kernel = .init(gpa, options.limits, provider.format.measure),
            .inbox = .{ .gpa = gpa, .io = io },
            .step_arena = .init(gpa),
            .scratch = .init(gpa),
        };
    }

    pub fn deinit(runtime: *Runtime) void {
        // The tasks of the transport end first: they point to the inbox.
        runtime.ports.transport.deinit();

        for (runtime.calls.values()) |*call| call.stream.deinit(runtime.gpa);

        runtime.calls.deinit(runtime.gpa);
        runtime.sinks.deinit(runtime.gpa);
        runtime.scratch.deinit();
        runtime.step_arena.deinit();
        runtime.kernel.deinit();
        runtime.ports.storage.deinit();
    }

    /// Opens a connection in the role the host established for it. The
    /// lines for the client go to `sink`, which outlives the connection.
    pub fn open(runtime: *Runtime, role: Role, sink: *Writer) Error!ConnectionId {
        try runtime.sinks.ensureUnusedCapacity(runtime.gpa, 1);

        const connection = runtime.freshConnection();
        const output = try runtime.step(.{ .opened = .{ .connection = connection, .role = role } });

        runtime.sinks.putAssumeCapacityNoClobber(connection, .{ .writer = sink });

        try runtime.settle(null, output);
        try runtime.finish();

        return connection;
    }

    /// Closes a connection. One that is closed already is passed over.
    pub fn close(runtime: *Runtime, connection: ConnectionId) Error!void {
        if (!runtime.sinks.orderedRemove(connection)) return;

        const output = try runtime.step(.{ .closed = connection });

        try runtime.settle(null, output);
        try runtime.finish();
    }

    pub fn connected(runtime: *const Runtime, connection: ConnectionId) bool {
        return runtime.sinks.contains(connection);
    }

    /// Takes one message of a client: a line without its end.
    pub fn receive(runtime: *Runtime, connection: ConnectionId, line: []const u8) Error!void {
        if (line.len > runtime.options.line_len) return runtime.refuseOverlong(connection);

        _ = runtime.scratch.reset(.{ .retain_with_limit = retained_len });

        var diagnostics: wire.Diagnostics = .{};

        const request = wire.decode(runtime.scratch.allocator(), line, &diagnostics) catch |err| {
            const refused: Failure = switch (err) {
                error.OutOfMemory => .{ .code = .failed },
                else => |malformed| wire.refusal(malformed),
            };

            return runtime.refuse(connection, diagnostics.id, refused);
        };

        // A step that fails leaves the state as it was, so the command is
        // refused and nothing else follows from it.
        const output = runtime.step(.{ .command = .{ .connection = connection, .command = request.command } }) catch
            return runtime.refuse(connection, request.id, .{ .code = .failed });

        try runtime.settle(.{ .connection = connection, .id = request.id }, output);
        try runtime.finish();
    }

    /// Refuses a message that was too long to be read as a line.
    fn refuseOverlong(runtime: *Runtime, connection: ConnectionId) Error!void {
        return runtime.refuse(connection, null, .{ .code = .invalid_request });
    }

    /// Carries forward the calls that move when the host says, until each
    /// one waits or has ended. A call that reports through the inbox moves
    /// by itself.
    pub fn pump(runtime: *Runtime) Error!void {
        const transport = &runtime.ports.transport;

        transport.release();

        while (transport.next()) |event| try runtime.take(event);

        try runtime.finish();
    }

    /// Takes what a task handed to the inbox. The end of the stream of a
    /// client is the host's to act on, and the arrival the host's to free.
    pub fn deliver(runtime: *Runtime, arrival: inbox_zig.Arrival) Error!void {
        switch (arrival) {
            .line => |line| {
                try runtime.receive(line.connection, line.bytes);
                try runtime.pump();
            },
            .unread => |unread| try runtime.refuse(unread.connection, null, .{ .code = switch (unread.why) {
                .too_long => .invalid_request,
                .no_memory => .failed,
            } }),
            .call => |event| {
                try runtime.take(event);
                try runtime.finish();
            },
            .ended => {},
        }
    }

    /// Whether a call is in progress that reports through the inbox.
    pub fn calling(runtime: *const Runtime) bool {
        return runtime.ports.transport.reporting();
    }

    fn refuse(runtime: *Runtime, connection: ConnectionId, id: ?wire.RequestId, refused: Failure) Error!void {
        if (runtime.sinks.getPtr(connection)) |sink| sink.send(.{ .failure = .{ .id = id, .refused = refused } });

        try runtime.finish();
    }

    fn freshConnection(runtime: *Runtime) ConnectionId {
        while (true) {
            runtime.last_connection +%= 1;

            const connection: ConnectionId = @fromBackingInt(runtime.last_connection);

            if (!runtime.sinks.contains(connection)) return connection;
        }
    }

    /// One step of the kernel, with the time and the entropy of the ports.
    /// What it yields holds until the next step.
    fn step(runtime: *Runtime, what: Input.What) Allocator.Error!Output {
        _ = runtime.step_arena.reset(.{ .retain_with_limit = retained_len });

        var entropy: [kernel_zig.entropy_len]u8 = undefined;

        runtime.ports.entropy.fill(&entropy);

        return runtime.kernel.step(runtime.step_arena.allocator(), .{
            .now = runtime.ports.clock.now(),
            .entropy = entropy,
            .what = what,
        });
    }

    /// Carries out what a step yielded.
    fn settle(runtime: *Runtime, asked: ?Asked, output: Output) Error!void {
        // The storage takes the changes before anyone hears of them.
        try runtime.ports.storage.append(runtime.step_arena.allocator(), output.records);

        for (output.deliveries) |delivery| {
            if (runtime.sinks.getPtr(delivery.connection)) |sink| sink.send(.{ .event = delivery.event });
        }

        // The answer comes after the events of its command, so that a
        // client that has it has seen everything the command changed.
        if (output.answer) |answer| {
            const command = asked.?;

            if (runtime.sinks.getPtr(command.connection)) |sink| {
                sink.send(switch (answer) {
                    .reply => |accepted| .{ .reply = .{ .id = command.id, .accepted = accepted } },
                    .refused => |refused| .{ .failure = .{ .id = command.id, .refused = refused } },
                });
            }
        }

        // A step starts one generation at most. One whose call cannot
        // begin ends after the loop, because its end is a step of its own,
        // and a step takes back the memory `output` lies in.
        var stillborn: ?struct { GenerationId, transport_zig.Transport.StartError } = null;

        for (output.effects) |request| {
            runtime.execute(request) catch |err| {
                std.debug.assert(stillborn == null);

                stillborn = .{ request.generate.generation, err };
            };
        }

        const generation, const fault = stillborn orelse return;

        switch (fault) {
            // The transport is as busy as the host allows, which a client
            // answers by trying again, as it does a provider that is busy.
            error.TooManyCalls => try runtime.fail(generation, .unavailable),
            error.OutOfMemory, error.ConcurrencyUnavailable => try runtime.abandon(generation),
        }
    }

    fn execute(runtime: *Runtime, request: effects.Request) transport_zig.Transport.StartError!void {
        switch (request) {
            .generate => |generate| {
                const provider = runtime.provider;
                const call = try provider.format.encode(runtime.step_arena.allocator(), provider.target, generate);

                try runtime.calls.ensureUnusedCapacity(runtime.gpa, 1);
                try runtime.ports.transport.start(&runtime.inbox, generate.generation, call);

                runtime.calls.putAssumeCapacityNoClobber(generate.generation, .{});
            },
            .cancel => |cancel| runtime.drop(cancel.generation),
        }
    }

    /// Ends a call on this side. One that has ended is passed over.
    fn drop(runtime: *Runtime, generation: GenerationId) void {
        runtime.ports.transport.cancel(generation);

        var entry = runtime.calls.fetchOrderedRemove(generation) orelse return;

        entry.value.stream.deinit(runtime.gpa);
    }

    /// Takes what the transport brought for one call.
    fn take(runtime: *Runtime, event: inbox_zig.Call) Error!void {
        const generation = event.generation;

        // The call was dropped while its event was on the way.
        if (!runtime.calls.contains(generation)) return;

        switch (event.what) {
            .chunk => |bytes| try runtime.decode(generation, bytes),
            .ended => try runtime.end(generation),
            .failed => |category| try runtime.fail(generation, .{ .category = category }),
            .refused => |refused| {
                _ = runtime.scratch.reset(.{ .retain_with_limit = retained_len });

                // The words of the fault lie in the scratch arena and in
                // the body, which both outlast the step that takes them.
                const fault = runtime.provider.format.refuse(runtime.scratch.allocator(), refused.status, refused.body);

                try runtime.fail(generation, fault);
            },
        }
    }

    fn decode(runtime: *Runtime, generation: GenerationId, bytes: []const u8) Error!void {
        _ = runtime.scratch.reset(.{ .retain_with_limit = retained_len });

        const stream = &runtime.calls.getPtr(generation).?.stream;
        const limit = runtime.options.pending_len;

        const next = stream.next(runtime.gpa, runtime.scratch.allocator(), runtime.provider.format, bytes, limit) catch |err| switch (err) {
            error.OutOfMemory => return runtime.abandon(generation),
            error.Malformed => return runtime.fail(generation, .invalid_response),
        };

        // The items go first, so that the text before a fault is kept
        // whatever the fault is. They lie in the scratch arena and in the
        // chunk, so the call that an item ends may be freed before the
        // kernel hears of the item.
        for (next.items) |item| {
            // Only the end of an answer ends its call. An item that tells
            // something about the answer leaves the call to go on.
            switch (item) {
                .delta, .input => {},
                .finished, .truncated, .failed => runtime.drop(generation),
            }

            try runtime.report(generation, item);

            // The item ended the generation, or the kernel ended it on an
            // item it could not take. What follows in the chunk is late.
            if (!runtime.calls.contains(generation)) return;
        }

        switch (next.fault orelse return) {
            .overlong => return runtime.fail(generation, .invalid_response),
            .out_of_memory => return runtime.abandon(generation),
        }
    }

    /// Ends a generation whose stream ended before an item ended its
    /// answer, as its format says such an answer ends.
    fn end(runtime: *Runtime, generation: GenerationId) Error!void {
        _ = runtime.scratch.reset(.{ .retain_with_limit = retained_len });

        const stream = &runtime.calls.getPtr(generation).?.stream;

        const ended = stream.end(runtime.scratch.allocator(), runtime.provider.format) catch |err| switch (err) {
            error.OutOfMemory => return runtime.abandon(generation),
            // What a format remembers is its own writing, so the fault is
            // none of the provider.
            error.Malformed => return runtime.fail(generation, .internal),
        };

        // A call whose answer an item ended was dropped with that item,
        // unless the step that took the item failed and left the call.
        const last = ended orelse effects.Item{ .failed = .internal };

        runtime.drop(generation);

        try runtime.report(generation, last);
    }

    fn fail(runtime: *Runtime, generation: GenerationId, fault: effects.Item.Fault) Error!void {
        runtime.drop(generation);

        try runtime.report(generation, .{ .failed = fault });
    }

    /// Tells the kernel what a call brought.
    fn report(runtime: *Runtime, generation: GenerationId, item: effects.Item) Error!void {
        const what: Input.What = .{ .effect = .{ .generation = generation, .item = item } };

        const output = runtime.step(what) catch retried: {
            // The failed step left the state as it was. The arena gives
            // back all it held, and the step is tried once more before the
            // generation is given up.
            _ = runtime.step_arena.reset(.free_all);

            break :retried runtime.step(what) catch return runtime.abandon(generation);
        };

        try runtime.settle(null, output);
    }

    /// Ends a generation that the runtime layer cannot carry on for want
    /// of memory. The text received so far stays, as after any failure.
    /// When even this step fails, the failure leaves the runtime layer.
    fn abandon(runtime: *Runtime, generation: GenerationId) Error!void {
        runtime.drop(generation);

        _ = runtime.step_arena.reset(.free_all);

        const output = try runtime.step(.{ .effect = .{ .generation = generation, .item = .{ .failed = .internal } } });

        try runtime.settle(null, output);
    }

    /// Ends an entry of the host: what was written goes out, and the
    /// connections whose clients are gone close.
    fn finish(runtime: *Runtime) Error!void {
        for (runtime.sinks.values()) |*sink| {
            if (sink.broken) continue;

            sink.writer.flush() catch {
                sink.broken = true;
            };
        }

        var index: usize = 0;

        while (index < runtime.sinks.count()) {
            if (runtime.sinks.values()[index].broken) {
                try runtime.close(runtime.sinks.keys()[index]);
            } else {
                index += 1;
            }
        }
    }
};
