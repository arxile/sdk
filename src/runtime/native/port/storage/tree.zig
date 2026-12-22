// SPDX-License-Identifier: MPL-2.0

//! The log of a tree: a line holds the records of one step, the events
//! that changed the tree as an operator sees them.

const std = @import("std");
const kernel_zig = @import("kernel");
const protocol = @import("protocol");

const log_zig = @import("log.zig");

const Allocator = std.mem.Allocator;
const Event = protocol.event.Event;
const Io = std.Io;
const Lines = log_zig.Lines;
const ReadError = log_zig.ReadError;
const TreeId = protocol.id.TreeId;
const TreeList = protocol.command.Reply.TreeList;

const form: log_zig.Form = .{ .name = "arxile.tree", .version = 1 };

/// The records of one step, as a storage writes them.
pub const Step = struct {
    records: []const Event,

    pub fn opens(step: Step) bool {
        return step.records[0].seq == 1;
    }

    pub fn write(step: Step, writer: *Io.Writer) Io.Writer.Error!void {
        if (step.opens()) try writer.writeAll(comptime form.opening());

        try std.json.Stringify.value(step.records, .{}, writer);
        try writer.writeByte('\n');
    }
};

/// Hands the steps of a log to a restore, which is complete after.
pub const Replay = struct {
    gpa: Allocator,
    restore: *kernel_zig.Restore,

    /// Returns how many bytes of the log hold whole steps.
    pub fn read(replay: Replay, source: *Io.Reader) ReadError!u64 {
        var lines: Lines = .init(replay.gpa, source);
        defer lines.deinit();

        var arena: std.heap.ArenaAllocator = .init(replay.gpa);
        defer arena.deinit();

        try form.expect(arena.allocator(), &lines);

        while (try lines.next()) |line| {
            _ = arena.reset(.{ .retain_with_limit = log_zig.retained_len });

            try replay.restore.take(try parse(arena.allocator(), line));
        }

        try replay.restore.complete();

        return lines.whole;
    }
};

/// Takes from the first step what a client is shown of a tree that is not
/// open. It names every participant and every chat.
pub const Glance = struct {
    gpa: Allocator,
    arena: Allocator,
    id: TreeId,
    listed: TreeList.Listed = undefined,

    pub fn read(glance: *Glance, source: *Io.Reader) ReadError!u64 {
        const arena = glance.arena;

        var lines: Lines = .init(glance.gpa, source);
        defer lines.deinit();

        try form.expect(arena, &lines);

        const line = try lines.next() orelse return error.Damaged;
        const records = try parse(arena, try arena.dupe(u8, line));

        if (!records[0].tree.eql(glance.id) or records[0].body != .@"tree.created") return error.Damaged;

        const participants = records[0].body.@"tree.created".participants;

        var chats: std.ArrayList(TreeList.Listed.Chat) = .empty;

        for (records[1..]) |record| {
            if (record.body != .@"chat.created") continue;

            const chat = record.body.@"chat.created".chat;

            try chats.append(arena, .{ .id = chat.id, .name = chat.name });
        }

        glance.listed = .{ .tree = glance.id, .participants = participants, .chats = chats.items };

        if (!log_zig.legible(glance.listed)) return error.Damaged;

        return lines.whole;
    }
};

fn parse(arena: Allocator, line: []const u8) ReadError![]const Event {
    const records = try log_zig.parse([]const Event, arena, line, .{});

    return if (records.len == 0) error.Damaged else records;
}

/// The records of the current version, a line to each body they can have.
/// Files hold this form, so when a type of the protocol changes it, the
/// form gets a new version here, and `Replay` reads the one before as well.
const written =
    \\{tree:tree id,seq:u64,body}
    \\tree.created {participants:[{id:participant id,kind:human|character,name:text}],root:{id:node id,parent:?node id,author:?participant id,parts:[{visibility:<all|only:[participant id]>,content:<text:text>}],created:i64,origin:<plain|copy_of:node id|edit_of:node id>,incomplete:bool,provenance:?{assembler:u32,first:?node id,input:?{estimate:u64,reported:?u64}}}}
    \\chat.created {chat:{id:chat id,name:text,head:node id}}
    \\chat.moved {chat:chat id,head:node id}
    \\node.added {node:{id:node id,parent:?node id,author:?participant id,parts:[{visibility:<all|only:[participant id]>,content:<text:text>}],created:i64,origin:<plain|copy_of:node id|edit_of:node id>,incomplete:bool,provenance:?{assembler:u32,first:?node id,input:?{estimate:u64,reported:?u64}}}}
;

comptime {
    @setEvalBranchQuota(100_000);

    const now = shapeOfRecords();

    if (!std.mem.eql(u8, written, now)) {
        @compileError("a record is no longer written in the form of its version, and is now\n" ++ now);
    }
}

fn shapeOfRecords() []const u8 {
    const Body = protocol.event.Body;

    const event = @typeInfo(Event).@"struct";

    var text: []const u8 = "{";

    for (event.field_names, event.field_types) |field, Field| {
        text = text ++ if (Field == Body) field else field ++ ":" ++ log_zig.shape(Field) ++ ",";
    }

    text = text ++ "}";

    for (std.enums.values(protocol.event.Name)) |name| {
        if (!kernel_zig.durable(name)) continue;

        text = text ++ "\n" ++ @tagName(name) ++ " " ++ log_zig.shape(@FieldType(Body, @tagName(name)));
    }

    return text;
}

const testing = std.testing;

const tree: TreeId = .{ .bytes = @splat(0x11) };

const id_text = struct {
    const tree = "11111111-1111-1111-1111-111111111111";
    const root = "22222222-2222-2222-2222-222222222222";
    const chat = "33333333-3333-3333-3333-333333333333";
    const ann = "44444444-4444-4444-4444-444444444444";
};

const opening = "{\"format\":\"arxile.tree\",\"version\":1}\n";

/// A log of the first version, as its files are for good.
const kept = opening ++ created ++ said;

const created =
    "[{\"tree\":\"" ++ id_text.tree ++ "\",\"seq\":1,\"body\":{\"tree.created\":{\"participants\":[" ++
    "{\"id\":\"" ++ id_text.ann ++ "\",\"kind\":\"human\",\"name\":\"Ann\"}],\"root\":{\"id\":\"" ++ id_text.root ++
    "\",\"parent\":null,\"author\":null,\"parts\":[],\"created\":1,\"origin\":{\"plain\":{}},\"incomplete\":false,\"provenance\":null}}}}," ++
    "{\"tree\":\"" ++ id_text.tree ++ "\",\"seq\":2,\"body\":{\"chat.created\":{\"chat\":{\"id\":\"" ++ id_text.chat ++
    "\",\"name\":\"main\",\"head\":\"" ++ id_text.root ++ "\"}}}}]\n";

const said =
    "[{\"tree\":\"" ++ id_text.tree ++ "\",\"seq\":3,\"body\":{\"node.added\":{\"node\":{\"id\":\"55555555-5555-5555-5555-555555555555\"," ++
    "\"parent\":\"" ++ id_text.root ++ "\",\"author\":\"" ++ id_text.ann ++
    "\",\"parts\":[{\"visibility\":{\"only\":[\"" ++ id_text.ann ++ "\"]},\"content\":{\"text\":\"One\\ntwo \\u0000 três.\"}}]," ++
    "\"created\":2,\"origin\":{\"plain\":{}},\"incomplete\":true," ++
    "\"provenance\":{\"assembler\":1,\"first\":null,\"input\":{\"estimate\":3,\"reported\":null}}}}}}," ++
    "{\"tree\":\"" ++ id_text.tree ++ "\",\"seq\":4,\"body\":{\"chat.moved\":{\"chat\":\"" ++ id_text.chat ++
    "\",\"head\":\"55555555-5555-5555-5555-555555555555\"}}}]\n";

const Bench = struct {
    kernel: kernel_zig.Kernel,

    fn init(gpa: Allocator) Bench {
        return .{ .kernel = .init(gpa, .{}, undefined) };
    }

    fn read(bench: *Bench, bytes: []const u8) ReadError!u64 {
        var source: Io.Reader = .fixed(bytes);

        var restore: kernel_zig.Restore = .init(&bench.kernel, tree);
        defer restore.deinit();

        const replay: Replay = .{ .gpa = bench.kernel.gpa, .restore = &restore };
        const whole = try replay.read(&source);

        try restore.commit();

        return whole;
    }
};

test "a log of the first version is read, and written again byte for byte" {
    var bench: Bench = .init(testing.allocator);
    defer bench.kernel.deinit();

    try testing.expectEqual(kept.len, try bench.read(kept));

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var again: Io.Writer.Allocating = .init(arena.allocator());

    for ([_][]const u8{ created, said }) |line| {
        const step: Step = .{ .records = try parse(arena.allocator(), line) };

        try step.write(&again.writer);
    }

    try testing.expectEqualStrings(kept, again.written());
}

test "a step that was not written to its end is passed over, wherever it was cut" {
    const before = kept.len - said.len;

    for (0..said.len) |len| {
        var bench: Bench = .init(testing.allocator);
        defer bench.kernel.deinit();

        try testing.expectEqual(before, try bench.read(kept[0 .. before + len]));
    }

    // The file has its new length, and a block of it was never written.
    var holed = kept.*;

    @memset(holed[before + 8 ..][0..16], 0);

    var bench: Bench = .init(testing.allocator);
    defer bench.kernel.deinit();

    try testing.expectEqual(before, try bench.read(&holed));
}

test "a log that no core wrote is damaged, and one of a newer core is newer" {
    const Case = struct { ReadError, []const u8 };

    const cases = [_]Case{
        .{ error.Damaged, "" },
        .{ error.Damaged, "\n" },
        .{ error.Damaged, opening },
        .{ error.Damaged, created },
        .{ error.Damaged, "{\"format\":\"arxile.tree\",\"version\":0}\n" ++ created },
        .{ error.Damaged, "{\"format\":\"another\",\"version\":1}\n" ++ created },
        .{ error.Damaged, "{\"format\":\"arxile.tree\"}\n" ++ created },
        .{ error.Newer, "{\"format\":\"arxile.tree\",\"version\":2,\"more\":[1]}\n[{\"unknown\":{}}]\n" },
        .{ error.Damaged, opening ++ created ++ "\n" ++ said },
        .{ error.Damaged, opening ++ created ++ "[]\n" },
        .{ error.Damaged, opening ++ created ++ "{}\n" },
        .{ error.Damaged, opening ++ created ++ "[{\"seq\":3}]\n" },
        .{ error.Damaged, opening ++ created ++ said ++ said },
        // A line that others follow was acknowledged.
        .{ error.Damaged, opening ++ created ++ "\x00\x00\n" ++ said },
        .{ error.Damaged, opening ++ created ++ said[0 .. said.len - 9] ++ "\n" ++ said },
    };

    for (cases, 0..) |case, index| {
        errdefer std.debug.print("case {d}\n", .{index});

        const expected, const bytes = case;

        var bench: Bench = .init(testing.allocator);
        defer bench.kernel.deinit();

        try testing.expectError(expected, bench.read(bytes));
        try testing.expectEqual(0, bench.kernel.trees.count());
    }
}

test "a glance takes the first step and looks no further" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var source: Io.Reader = .fixed(opening ++ created ++ "what follows is not looked at");
    var glance: Glance = .{ .gpa = testing.allocator, .arena = arena.allocator(), .id = tree };

    _ = try glance.read(&source);

    try testing.expectEqualStrings("Ann", glance.listed.participants[0].name);
    try testing.expectEqualStrings("main", glance.listed.chats[0].name);
}

test "a failed allocation while a log is read leaves nothing" {
    const attempt = struct {
        fn attempt(gpa: Allocator) !void {
            var bench: Bench = .init(gpa);
            defer bench.kernel.deinit();

            _ = try bench.read(kept);
        }
    }.attempt;

    try testing.checkAllAllocationFailures(testing.allocator, attempt, .{});
}

test "arbitrary bytes are read as a tree or refused" {
    try testing.fuzz({}, fuzzRead, .{ .corpus = &.{
        log_zig.seed(kept),
        log_zig.seed(kept[0 .. kept.len - 9]),
        log_zig.seed(opening ++ created),
    } });
}

fn fuzzRead(context: void, smith: *testing.Smith) !void {
    _ = context;

    var buffer: [4096]u8 = undefined;

    const bytes = buffer[0..smith.slice(&buffer)];

    var bench: Bench = .init(testing.allocator);
    defer bench.kernel.deinit();

    const whole = bench.read(bytes) catch |err| switch (err) {
        error.Damaged, error.Newer => return,
        else => return err,
    };

    try testing.expect(whole <= bytes.len);

    // What was cut off is all that kept the log from being whole.
    var again: Bench = .init(testing.allocator);
    defer again.kernel.deinit();

    try testing.expectEqual(whole, try again.read(bytes[0..@intCast(whole)]));
    try testing.expectEqual(bench.kernel.fingerprint(), again.kernel.fingerprint());
}
