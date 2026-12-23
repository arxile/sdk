// SPDX-License-Identifier: MPL-2.0

//! The native runtime layer. It feeds the kernel what the clients send and
//! what the transport brings, and carries out what each step yields: the
//! storage takes the changes first, the clients hear of them after, and
//! the effects run last.
//!
//! It steps the kernel on one thread, the one of its host, and waits there
//! only for the storage and for a task that it ends. What the tasks beside
//! that thread bring, the messages of a client and the answers of a
//! provider, reaches it through the inbox, and the host hands each arrival
//! over as it takes it.

const std = @import("std");
const effects = @import("effects");
const extensions = @import("extensions");
const kernel_zig = @import("kernel");
const protocol = @import("protocol");

const Clock = @import("port/clock.zig").Clock;
const Entropy = @import("port/entropy.zig").Entropy;
const Shelf = @import("shelf.zig").Shelf;
const inbox_zig = @import("port/inbox.zig");
const storage_zig = @import("port/storage.zig");
const transport_zig = @import("port/transport.zig");

const Allocator = std.mem.Allocator;
const ConnectionId = kernel_zig.ConnectionId;
const Failure = protocol.failure.Failure;
const GenerationId = protocol.id.GenerationId;
const Input = kernel_zig.Input;
const Output = kernel_zig.Output;
const Role = protocol.model.Role;
const TreeId = protocol.id.TreeId;
const Writer = std.Io.Writer;
const wire = protocol.wire;

/// The bounds of what the runtime layer takes from outside, beside those
/// of the kernel. The host sets them for the memory it has.
pub const Options = struct {
    limits: kernel_zig.Limits = .{},
    /// The bytes of one message of a client. The longest is the one that
    /// puts a version of a definition.
    line_len: usize = 16 << 20,
    /// The bytes of an answer that do not yet form an item.
    pending_len: usize = 16 << 20,
    /// The bytes of memory that the definitions of one command may take, and
    /// that they are kept in for the next.
    bodies_len: usize = 64 << 20,

    comptime {
        (Options{}).expectSound();
    }

    /// Limits that contradict each other are a mistake of the host, which
    /// is told at its start and not at the end of a reply that is then lost.
    fn expectSound(options: Options) void {
        const limits = options.limits;

        // What a client read it can put again, and the storage can hold.
        expect(limits.definition_len < options.line_len, "a version of `definition_len` bytes has no room in a message of `line_len`");
        expect(options.line_len < storage_zig.line_len, "a message of `line_len` bytes has no room in the storage");

        // A reply that the storage does not hold is lost at its end.
        expect(limits.generated_len * storage_zig.escape_len < storage_zig.line_len, "a reply of `generated_len` bytes has no room in the storage");

        // A provider may end an answer with an event that repeats all of
        // its text, in which JSON escapes some characters.
        expect(limits.generated_len * 2 <= options.pending_len, "an event that repeats a reply of `generated_len` bytes has no room in `pending_len`");
    }

    fn expect(holds: bool, comptime otherwise: []const u8) void {
        if (holds) return;

        if (@inComptime()) @compileError(otherwise) else @panic(otherwise);
    }
};

/// What the runtime layer reaches the outside through. It owns them.
pub const Ports = struct {
    clock: Clock,
    entropy: Entropy,
    storage: storage_zig.Storage,
    transport: transport_zig.Transport,
};

/// The wire format the calls are written in, and what a call takes from
/// the connection it is made over. A host sets both at its start, until a
/// chat binds its own.
pub const Provider = struct {
    format: effects.format.Format = extensions.scripted.format,
    target: effects.format.Target = .{},

    /// The provider as the kernel knows it.
    fn carrier(provider: Provider) Input.Carrier {
        return .{
            .named = .{ .format = provider.format.name, .model = provider.target.model },
            .measure = provider.format.measure,
        };
    }
};

/// A failure that leaves a step half carried out: memory ran out where not
/// even the end of a generation could be told. The state of the kernel is
/// whole, but the clients no longer agree with it, so the host stops the
/// runtime layer.
pub const Error = Allocator.Error;

/// Takes back what an arena gave out for the last step or message. It keeps
/// a part for the next, so that one large command does not hold its memory
/// for good.
fn emptied(arena: *std.heap.ArenaAllocator) Allocator {
    _ = arena.reset(.{ .retain_with_limit = 1 << 20 });

    return arena.allocator();
}

/// One line to a client.
const Message = union(enum) {
    event: protocol.event.Event,
    notice: protocol.notice.Notice,
    reply: struct { id: wire.RequestId, accepted: protocol.command.Reply },
    /// The id is null when the request was too malformed to have one.
    failure: struct { id: ?wire.RequestId, refused: Failure },

    fn write(message: Message, writer: *Writer) Writer.Error!void {
        switch (message) {
            .event => |event| try wire.encodeEvent(writer, event),
            .notice => |notice| try wire.encodeNotice(writer, notice),
            .reply => |reply| try wire.encodeReply(writer, reply.id, reply.accepted),
            .failure => |failure| try wire.encodeFailure(writer, failure.id, failure.refused),
        }

        try writer.writeByte('\n');
    }
};

/// A call to a provider that is in progress.
const Call = struct {
    /// The format the request was written in, which reads the answer
    /// whatever the next request is written in.
    format: effects.format.Format,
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
    provider: Provider,
    kernel: kernel_zig.Kernel,
    shelf: Shelf,
    /// Where the tasks beside the thread of the host hand over what they
    /// bring. The runtime layer stays where it is once a task points here.
    inbox: inbox_zig.Inbox,
    /// Holds what one step of the kernel yields, until the next step.
    step_arena: std.heap.ArenaAllocator,
    /// Holds what one message or one chunk of an answer decodes into.
    scratch: std.heap.ArenaAllocator,
    /// Where the lines for each client go. Null once a write failed: the
    /// client is gone, and its connection closes before the call of the
    /// host in hand returns.
    sinks: std.array_hash_map.Auto(ConnectionId, ?*Writer) = .empty,
    calls: std.array_hash_map.Auto(GenerationId, Call) = .empty,
    /// The number the last connection took.
    last_connection: u32 = 0,

    /// `gpa` is used from the tasks of the transport as well, so it is
    /// safe to use from several threads when the transport has tasks.
    pub fn init(gpa: Allocator, io: std.Io, options: Options, ports: Ports, provider: Provider) Runtime {
        options.expectSound();

        return .{
            .gpa = gpa,
            .options = options,
            .ports = ports,
            .provider = provider,
            .kernel = .init(gpa, options.limits),
            .shelf = .init(gpa, options.bodies_len),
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
        runtime.shelf.deinit();
        runtime.kernel.deinit();
        runtime.ports.storage.deinit();
    }

    /// Opens a connection in the role the host established for it. The
    /// lines for the client go to `sink`, which outlives the connection.
    pub fn open(runtime: *Runtime, role: Role, sink: *Writer) Error!ConnectionId {
        try runtime.sinks.ensureUnusedCapacity(runtime.gpa, 1);

        const connection = runtime.freshConnection();
        const output = try runtime.step(.{ .opened = .{ .connection = connection, .role = role } });

        runtime.sinks.putAssumeCapacityNoClobber(connection, sink);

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
        if (line.len > runtime.options.line_len) return runtime.refuse(connection, null, .{ .code = .invalid_request });

        var diagnostics: wire.Diagnostics = .{};

        const request = wire.decode(emptied(&runtime.scratch), line, &diagnostics) catch |err| {
            const refused: Failure = switch (err) {
                error.OutOfMemory => .{ .code = .failed },
                else => |malformed| wire.refusal(malformed),
            };

            return runtime.refuse(connection, diagnostics.id, refused);
        };

        // A step that fails leaves the state as it was, so the command is
        // refused and nothing else follows from it.
        const output = runtime.ask(.{ .connection = connection, .command = request.command }) catch |err|
            return runtime.refuse(connection, request.id, .{ .code = storage_zig.code(err) });

        try runtime.settle(.{ .connection = connection, .id = request.id }, output);
        try runtime.finish();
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
            .unread => |unread| try runtime.refuse(unread.connection, null, .{ .code = unread.code }),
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
        runtime.send(connection, .{ .failure = .{ .id = id, .refused = refused } });

        try runtime.finish();
    }

    /// Writes a line to a client. One that is gone is passed over.
    fn send(runtime: *Runtime, connection: ConnectionId, message: Message) void {
        const sink = runtime.sinks.getPtr(connection) orelse return;
        const writer = sink.* orelse return;

        message.write(writer) catch {
            sink.* = null;
        };
    }

    /// Gives the kernel a command, and answers from the storage what only
    /// the storage can answer. What it yields holds until the next step.
    fn ask(runtime: *Runtime, sent: Input.Sent) storage_zig.ReadError!Output {
        // The command is given again for each definition that it names and
        // the state does not know yet, and once for what they hold.
        var asked = sent;

        const lookup = while (true) {
            const output = try runtime.step(.{ .command = asked });

            switch (output.answer.?) {
                .reply, .refused => return output,
                .lookup => |lookup| break lookup,
                .unknown => |unknown| {
                    if (try runtime.learn(unknown)) |refused| return .{ .answer = .{ .refused = refused } };
                },
                // The list lies beside the command, which outlives its
                // steps.
                .unread => |references| asked.read = try runtime.shelf.read(runtime.scratch.allocator(), &runtime.ports.storage, references),
            }
        };

        const storage = &runtime.ports.storage;
        const arena = emptied(&runtime.step_arena);

        const reply: protocol.command.Reply = switch (lookup) {
            .list => .{ .@"tree.list" = try storage.list(arena) },
            .open => |tree| reply: {
                try runtime.load(tree);

                break :reply .{ .@"tree.open" = .{} };
            },
            .definitions => .{ .@"definition.list" = try storage.definitions(arena) },
            .definition => |named| .{ .@"definition.read" = try storage.find(arena, named.definition, named.version) },
        };

        return .{ .answer = .{ .reply = reply } };
    }

    /// Tells the kernel which versions a definition has. When the storage
    /// cannot say, the command that names it is refused with what this
    /// returns.
    fn learn(runtime: *Runtime, unknown: kernel_zig.Answer.Unknown) Allocator.Error!?Failure {
        const arena = emptied(&runtime.step_arena);

        const known = runtime.ports.storage.index(arena, unknown.definition) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.NotFound => unknown.absent,
            else => |other| .{ .code = storage_zig.code(other), .needs = unknown.absent.needs },
        };

        try runtime.kernel.know(unknown.definition, known.kind, known.labels);

        return null;
    }

    /// Brings a tree that is not in the state from the storage. When it
    /// fails, the tree is still not there.
    fn load(runtime: *Runtime, tree: TreeId) storage_zig.ReadError!void {
        var restore: kernel_zig.Restore = .init(&runtime.kernel, tree);
        defer restore.deinit();

        try runtime.ports.storage.load(&restore);
        try restore.commit();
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
        var entropy: [kernel_zig.entropy_len]u8 = undefined;

        runtime.ports.entropy.fill(&entropy);

        const reading = runtime.ports.clock.read();

        return runtime.kernel.step(emptied(&runtime.step_arena), .{
            .now = reading.time,
            .offset = reading.offset,
            .entropy = entropy,
            .carrier = runtime.provider.carrier(),
            .what = what,
        });
    }

    /// Carries out what a step yielded.
    fn settle(runtime: *Runtime, asked: ?Asked, output: Output) Error!void {
        // The storage takes the changes before anyone hears of them.
        runtime.keep(output) catch return runtime.undo(asked, output);

        for (output.deliveries) |delivery| runtime.send(delivery.connection, .{ .event = delivery.event });
        for (output.announcements) |given| runtime.send(given.connection, .{ .notice = given.notice });

        // The answer comes after the events of its command, so that a
        // client that has it has seen everything the command changed.
        if (output.answer) |answer| {
            const command = asked.?;

            runtime.send(command.connection, switch (answer) {
                .reply => |accepted| .{ .reply = .{ .id = command.id, .accepted = accepted } },
                .refused => |refused| .{ .failure = .{ .id = command.id, .refused = refused } },
                // `ask` answered it from the storage.
                .lookup, .unknown, .unread => unreachable,
            });
        }

        // A step starts one generation at most. One whose call cannot
        // begin ends after the loop, because its end is a step of its own,
        // and a step takes back the memory `output` lies in.
        var stillborn: ?struct { GenerationId, transport_zig.Transport.StartError } = null;

        for (output.effects) |request| switch (request) {
            .generate => |generate| runtime.begin(generate) catch |err| {
                std.debug.assert(stillborn == null);

                stillborn = .{ generate.generation, err };
            },
            .cancel => |cancel| runtime.drop(cancel.generation),
        };

        const generation, const fault = stillborn orelse return;

        switch (fault) {
            // The transport is as busy as the host allows, which a client
            // answers by trying again, as it does a provider that is busy.
            error.TooManyCalls => try runtime.fail(generation, .unavailable),
            // The format broke its word, which is no fault of the provider.
            error.InvalidCall => try runtime.fail(generation, .internal),
            error.ConcurrencyUnavailable, error.OutOfMemory => try runtime.abandon(generation),
        }
    }

    /// Stores what a step changed.
    fn keep(runtime: *Runtime, output: Output) storage_zig.AppendError!void {
        const storage = &runtime.ports.storage;

        try storage.append(output.records);

        const change = output.change orelse return;

        try storage.change(change);

        switch (change) {
            .added => {},
            // What was removed is not kept in memory either.
            .removed => |removed| runtime.shelf.drop(removed.definition, removed.version),
        }
    }

    /// Takes back a step whose changes the storage did not take. The tree
    /// leaves the state and is read again, as it was before the step. When
    /// it cannot be read either, it stays closed, and a client that needs
    /// it opens it. A definition is read again by the command that needs it.
    fn undo(runtime: *Runtime, asked: ?Asked, output: Output) Error!void {
        // An answer that ended does not begin again, so its generation is
        // over although the storage did not take what it left.
        for (output.deliveries) |delivery| {
            const ended = endsGeneration(delivery.event.body) orelse continue;

            runtime.send(delivery.connection, .{ .event = .{
                .tree = delivery.event.tree,
                .seq = output.records[0].seq - 1,
                .body = .{ .@"generation.failed" = .{
                    .generation = ended,
                    .category = .internal,
                    .node = null,
                    .message = null,
                } },
            } });
        }

        if (asked) |command| {
            runtime.send(command.connection, .{ .failure = .{ .id = command.id, .refused = .{ .code = .failed } } });
        }

        if (output.change) |change| return runtime.kernel.forget(switch (change) {
            inline else => |changed| changed.definition,
        });

        for (output.effects) |request| switch (request) {
            // The generation ends with the tree, below.
            .generate => {},
            .cancel => |cancel| runtime.drop(cancel.generation),
        };

        const first = output.records[0];
        const dropped = try runtime.step(.{ .dropped = first.tree });

        try runtime.settle(null, dropped);

        // Before its first step a tree was not there, and one that is
        // stored under its id is another.
        if (first.seq != 1) runtime.load(first.tree) catch {};
    }

    fn begin(runtime: *Runtime, generate: effects.Request.Generate) transport_zig.Transport.StartError!void {
        const provider = runtime.provider;
        const call = try provider.format.encode(runtime.step_arena.allocator(), provider.target, generate);

        try runtime.calls.ensureUnusedCapacity(runtime.gpa, 1);
        try runtime.ports.transport.start(&runtime.inbox, generate.generation, call);

        runtime.calls.putAssumeCapacityNoClobber(generate.generation, .{ .format = provider.format });

        if (call.resumes) |node| runtime.kernel.resumed(generate.generation, node);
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
        const call = runtime.calls.getPtr(generation) orelse return;

        switch (event.what) {
            .chunk => |bytes| try runtime.decode(generation, call, bytes),
            .ended => try runtime.end(generation, call),
            .failed => |category| try runtime.fail(generation, .{ .category = category }),
            .refused => |refused| {
                // The words of the fault lie in the scratch arena and in
                // the body, which both outlast the step that takes them.
                const fault = call.format.refuse(emptied(&runtime.scratch), refused.status, refused.body);

                try runtime.fail(generation, fault);
            },
        }
    }

    /// `call` is gone once an item of the chunk ended it.
    fn decode(runtime: *Runtime, generation: GenerationId, call: *Call, bytes: []const u8) Error!void {
        const limit = runtime.options.pending_len;

        const next = call.stream.next(runtime.gpa, emptied(&runtime.scratch), call.format, bytes, limit) catch |err| switch (err) {
            error.OutOfMemory => return runtime.abandon(generation),
            error.Malformed => return runtime.fail(generation, .invalid_response),
        };

        // The items go first, so that the text before a fault is kept
        // whatever the fault is. They lie in the scratch arena and in the
        // chunk, so the call that an item ends may be freed before the
        // kernel hears of the item.
        for (next.items) |item| {
            if (item.ends()) runtime.drop(generation);

            try runtime.report(generation, item);

            // The item ended the generation, or the kernel ended it on an
            // item it could not take. What follows in the chunk is late.
            if (!runtime.calls.contains(generation)) return;
        }

        switch (next.fault orelse return) {
            .overlong => return runtime.fail(generation, .invalid_response),
            .out_of_memory => return runtime.abandon(generation),
            .broken => return runtime.fail(generation, .internal),
        }
    }

    /// Ends a generation whose stream ended before an item ended its
    /// answer, as its format says such an answer ends.
    fn end(runtime: *Runtime, generation: GenerationId, call: *Call) Error!void {
        const ended = call.stream.end(emptied(&runtime.scratch), call.format) catch |err| switch (err) {
            error.OutOfMemory => return runtime.abandon(generation),
            // What a format remembers is its own writing, so the fault is
            // none of the provider.
            error.Malformed => return runtime.fail(generation, .internal),
        };

        // A call whose answer an item ended was dropped with that item,
        // unless the step that took the item failed and left the call.
        const last: effects.Item = ended orelse .{ .failed = .internal };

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
            const writer = sink.* orelse continue;

            writer.flush() catch {
                sink.* = null;
            };
        }

        var index: usize = 0;

        while (index < runtime.sinks.count()) {
            if (runtime.sinks.values()[index] == null) {
                try runtime.close(runtime.sinks.keys()[index]);
            } else {
                index += 1;
            }
        }
    }
};

/// The generation that an event ends, or null when it ends none.
fn endsGeneration(body: protocol.event.Body) ?GenerationId {
    return switch (body) {
        inline .@"generation.finished", .@"generation.canceled", .@"generation.failed" => |data| data.generation,
        .@"tree.created",
        .@"chat.created",
        .@"chat.moved",
        .@"chat.bound",
        .@"node.added",
        .@"generation.started",
        .@"generation.delta",
        => null,
    };
}
