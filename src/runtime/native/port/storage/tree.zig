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

const form: log_zig.Form = .{ .format = "arxile.tree", .version = 3 };

/// The records of one step, as a storage writes them.
pub const Step = struct {
    records: []const Event,

    pub const log_form = form;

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
    restore: *kernel_zig.Restore,

    pub const Found = void;

    pub fn read(replay: Replay, lines: *Lines) ReadError!Found {
        var arena: std.heap.ArenaAllocator = .init(replay.restore.kernel.gpa);
        defer arena.deinit();

        try form.expect(arena.allocator(), lines);

        while (try lines.next()) |line| {
            _ = arena.reset(.{ .retain_with_limit = log_zig.retained_len });

            try replay.restore.take(try parse(arena.allocator(), line));
        }

        try replay.restore.complete();
    }
};

/// Takes from the first step what a client is shown of a tree that is not
/// open. It names every participant and every chat.
pub const Glance = struct {
    arena: Allocator,
    id: TreeId,

    pub const Found = TreeList.Listed;

    pub fn read(glance: Glance, lines: *Lines) ReadError!Found {
        const arena = glance.arena;

        try form.expect(arena, lines);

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

        const listed: Found = .{ .tree = glance.id, .participants = participants, .chats = chats.items };

        return if (log_zig.legible(listed)) listed else error.Damaged;
    }
};

fn parse(arena: Allocator, line: []const u8) ReadError![]const Event {
    const records = try log_zig.parse([]const Event, arena, line, .{});

    return if (records.len == 0) error.Damaged else records;
}

/// The records of the current version, a line to each body they can have.
/// Files hold this form, so when a type of the protocol changes it, the
/// form gets a new version here, and `Replay` reads the ones before as well.
/// What a version added has a default in its type, which stands for it in an
/// older file.
const written =
    \\{tree:tree id,seq:u64,body}
    \\tree.created {participants:[{id:participant id,kind:human|character,name:text}],root:{id:node id,parent:?node id,author:?participant id,parts:[{visibility:<all|only:[participant id]>,content:<text:text>}],created:i64,origin:<plain|copy_of:node id|edit_of:node id>,incomplete:bool,provenance:?{assembler:u32,resumes:?node id,first:?node id,input:?{estimate:u64,reported:?u64,head:u64,tail:u64,lean:bool},carrier:?{format:text,model:text},bindings:?[{participant:participant id,seq:u64,binding:<human:{persona:?{definition:definition id,version:version id},lorebooks:[{definition:definition id,version:version id}]}|character:{card:?{definition:definition id,version:version id},lorebooks:[{definition:definition id,version:version id}],prompt:?{definition:definition id,version:version id},parameters:?{definition:definition id,version:version id},budget:{window:u32,reserve:u32,keep:u32}}>}],moment:?{time:i64,offset:?i32,seed:u32}}},offset:?i32}
    \\chat.created {chat:{id:chat id,name:text,head:node id,bindings:?[{participant:participant id,seq:u64,binding:<human:{persona:?{definition:definition id,version:version id},lorebooks:[{definition:definition id,version:version id}]}|character:{card:?{definition:definition id,version:version id},lorebooks:[{definition:definition id,version:version id}],prompt:?{definition:definition id,version:version id},parameters:?{definition:definition id,version:version id},budget:{window:u32,reserve:u32,keep:u32}}>}]}}
    \\chat.moved {chat:chat id,head:node id}
    \\chat.bound {chat:chat id,participant:?participant id,binding:?<human:{persona:?{definition:definition id,version:version id},lorebooks:[{definition:definition id,version:version id}]}|character:{card:?{definition:definition id,version:version id},lorebooks:[{definition:definition id,version:version id}],prompt:?{definition:definition id,version:version id},parameters:?{definition:definition id,version:version id},budget:{window:u32,reserve:u32,keep:u32}}>}
    \\node.added {node:{id:node id,parent:?node id,author:?participant id,parts:[{visibility:<all|only:[participant id]>,content:<text:text>}],created:i64,origin:<plain|copy_of:node id|edit_of:node id>,incomplete:bool,provenance:?{assembler:u32,resumes:?node id,first:?node id,input:?{estimate:u64,reported:?u64,head:u64,tail:u64,lean:bool},carrier:?{format:text,model:text},bindings:?[{participant:participant id,seq:u64,binding:<human:{persona:?{definition:definition id,version:version id},lorebooks:[{definition:definition id,version:version id}]}|character:{card:?{definition:definition id,version:version id},lorebooks:[{definition:definition id,version:version id}],prompt:?{definition:definition id,version:version id},parameters:?{definition:definition id,version:version id},budget:{window:u32,reserve:u32,keep:u32}}>}],moment:?{time:i64,offset:?i32,seed:u32}}}}
;

comptime {
    // Room for the form to grow, so that the build fails for what has
    // changed and not for the work of comparing it.
    @setEvalBranchQuota(10_000);

    form.expectShape(written, shapeOfRecords());
}

fn shapeOfRecords() []const u8 {
    const Body = protocol.event.Body;

    var text = log_zig.shapeAround(Event, Body);

    for (std.enums.values(protocol.event.Name)) |name| {
        if (!kernel_zig.durable(name)) continue;

        text = text ++ "\n" ++ @tagName(name) ++ " " ++ log_zig.shape(@FieldType(Body, @tagName(name)));
    }

    return text;
}

const seed = protocol.wire.check.seed;
const testing = std.testing;

const tree: TreeId = .{ .bytes = @splat(0x11) };

const id_text = struct {
    const tree = "11111111-1111-1111-1111-111111111111";
    const root = "22222222-2222-2222-2222-222222222222";
    const chat = "33333333-3333-3333-3333-333333333333";
    const ann = "44444444-4444-4444-4444-444444444444";
    const node = "55555555-5555-5555-5555-555555555555";
};

const opening = "{\"format\":\"arxile.tree\",\"version\":3}\n";

/// A log of the first version and one of the second, as their files are for
/// good.
const kept = "{\"format\":\"arxile.tree\",\"version\":1}\n" ++ created ++ said;
const kept_second = "{\"format\":\"arxile.tree\",\"version\":2}\n" ++
    creation(.{ .chat = ",\"bindings\":[]" }) ++
    saying(.{ .before = "\"resumes\":null,", .after = made }) ++
    bound;

/// A log of this version.
const current = opening ++
    creation(.{ .tree = ",\"offset\":120", .chat = ",\"bindings\":[]" }) ++
    saying(.{
        .before = "\"resumes\":null,",
        .input = ",\"head\":4,\"tail\":5,\"lean\":true",
        .after = made ++ ",\"moment\":{\"time\":7,\"offset\":-60,\"seed\":4294967295}",
    }) ++
    bound;

/// The steps as the first version wrote them.
const created = creation(.{});
const said = saying(.{});

/// What a provenance says of how its node was made, since the second.
const made = ",\"carrier\":{\"format\":\"scripted\",\"model\":\"\"},\"bindings\":[{\"participant\":\"" ++ id_text.ann ++
    "\",\"seq\":2,\"binding\":{\"human\":{\"persona\":null,\"lorebooks\":[]}}}]";

/// The step that creates the tree, with what later versions put after the
/// members that the tree and its chat had.
fn creation(comptime more: struct { tree: []const u8 = "", chat: []const u8 = "" }) []const u8 {
    return "[{\"tree\":\"" ++ id_text.tree ++ "\",\"seq\":1,\"body\":{\"tree.created\":{\"participants\":[" ++
        "{\"id\":\"" ++ id_text.ann ++ "\",\"kind\":\"human\",\"name\":\"Ann\"}],\"root\":{\"id\":\"" ++ id_text.root ++
        "\",\"parent\":null,\"author\":null,\"parts\":[],\"created\":1,\"origin\":{\"plain\":{}},\"incomplete\":false,\"provenance\":null}" ++ more.tree ++ "}}}," ++
        "{\"tree\":\"" ++ id_text.tree ++ "\",\"seq\":2,\"body\":{\"chat.created\":{\"chat\":{\"id\":\"" ++ id_text.chat ++
        "\",\"name\":\"main\",\"head\":\"" ++ id_text.root ++ "\"" ++ more.chat ++ "}}}}]\n";
}

/// The step that adds a node, with what later versions put before and after
/// the members that its provenance had, and after those of its input.
fn saying(comptime more: struct { before: []const u8 = "", input: []const u8 = "", after: []const u8 = "" }) []const u8 {
    return "[{\"tree\":\"" ++ id_text.tree ++ "\",\"seq\":3,\"body\":{\"node.added\":{\"node\":{\"id\":\"" ++ id_text.node ++
        "\",\"parent\":\"" ++ id_text.root ++ "\",\"author\":\"" ++ id_text.ann ++
        "\",\"parts\":[{\"visibility\":{\"only\":[\"" ++ id_text.ann ++ "\"]},\"content\":{\"text\":\"One\\ntwo \\u0000 três.\"}}]," ++
        "\"created\":2,\"origin\":{\"plain\":{}},\"incomplete\":true," ++
        "\"provenance\":{\"assembler\":1," ++ more.before ++ "\"first\":null,\"input\":{\"estimate\":3,\"reported\":null" ++ more.input ++ "}" ++ more.after ++ "}}}}}," ++
        "{\"tree\":\"" ++ id_text.tree ++ "\",\"seq\":4,\"body\":{\"chat.moved\":{\"chat\":\"" ++ id_text.chat ++
        "\",\"head\":\"" ++ id_text.node ++ "\"}}}]\n";
}

const bound =
    "[{\"tree\":\"" ++ id_text.tree ++ "\",\"seq\":5,\"body\":{\"chat.bound\":{\"chat\":\"" ++ id_text.chat ++
    "\",\"participant\":\"" ++ id_text.ann ++ "\",\"binding\":{\"human\":{\"persona\":" ++
    "{\"definition\":\"66666666-6666-6666-6666-666666666666\",\"version\":\"77777777-7777-7777-7777-777777777777\"}," ++
    "\"lorebooks\":[]}}}}}]\n";

const Bench = struct {
    kernel: kernel_zig.Kernel,

    fn init(gpa: Allocator) Bench {
        return .{ .kernel = .init(gpa, .{}) };
    }

    fn read(bench: *Bench, bytes: []const u8) ReadError!u64 {
        var source: Io.Reader = .fixed(bytes);

        var lines: Lines = .init(bench.kernel.gpa, &source);
        defer lines.deinit();

        var restore: kernel_zig.Restore = .init(&bench.kernel, tree);
        defer restore.deinit();

        const replay: Replay = .{ .restore = &restore };

        try replay.read(&lines);
        try restore.commit();

        return lines.whole;
    }
};

test "a log is read, and written again byte for byte" {
    var bench: Bench = .init(testing.allocator);
    defer bench.kernel.deinit();

    try testing.expectEqual(current.len, try bench.read(current));

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var again: Io.Writer.Allocating = .init(arena.allocator());
    var lines = std.mem.tokenizeScalar(u8, current[opening.len..], '\n');

    while (lines.next()) |line| {
        const step: Step = .{ .records = try parse(arena.allocator(), line) };

        try step.write(&again.writer);
    }

    try testing.expectEqualStrings(current, again.written());
}

test "a log of an older version holds the tree that the same steps make now" {
    const start = comptime opening ++ creation(.{ .tree = ",\"offset\":null", .chat = ",\"bindings\":[]" });
    const input = ",\"head\":0,\"tail\":0,\"lean\":false";
    const unsaid = ",\"carrier\":null,\"bindings\":null,\"moment\":null";

    // What a version did not say is null, or nothing.
    const cases = comptime [_][2][]const u8{
        .{ kept, start ++ saying(.{ .before = "\"resumes\":null,", .input = input, .after = unsaid }) },
        .{ kept_second, start ++ saying(.{ .before = "\"resumes\":null,", .input = input, .after = made ++ ",\"moment\":null" }) ++ bound },
    };

    for (cases) |case| {
        const older, const now = case;

        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();

        var expected: Bench = .init(testing.allocator);
        defer expected.kernel.deinit();

        _ = try expected.read(now);

        // The second was given its new first line, and the step that this
        // was done for never came: it was refused, or the core stopped.
        for ([_][]const u8{ older, try std.mem.concat(arena.allocator(), u8, &.{ opening, older[opening.len..] }) }) |log| {
            var bench: Bench = .init(testing.allocator);
            defer bench.kernel.deinit();

            try testing.expectEqual(log.len, try bench.read(log));
            try testing.expectEqual(expected.kernel.fingerprint(), bench.kernel.fingerprint());
        }
    }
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
        .{ error.Damaged, "{\"format\":\"arxile.tree\",\"version\":1,\"more\":[1]}\n" ++ created },
        .{ error.Newer, "{\"format\":\"arxile.tree\",\"version\":9,\"more\":[1]}\n[{\"unknown\":{}}]\n" },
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

    var lines: Lines = .init(testing.allocator, &source);
    defer lines.deinit();

    const glance: Glance = .{ .arena = arena.allocator(), .id = tree };
    const listed = try glance.read(&lines);

    try testing.expectEqualStrings("Ann", listed.participants[0].name);
    try testing.expectEqualStrings("main", listed.chats[0].name);
}

test "a failed allocation while a log is read leaves nothing" {
    const attempt = struct {
        fn attempt(gpa: Allocator) !void {
            var bench: Bench = .init(gpa);
            defer bench.kernel.deinit();

            _ = try bench.read(current);
        }
    }.attempt;

    try testing.checkAllAllocationFailures(testing.allocator, attempt, .{});
}

test "arbitrary bytes are read as a tree or refused" {
    try testing.fuzz({}, fuzzRead, .{ .corpus = &.{
        seed(kept),
        seed(kept[0 .. kept.len - 9]),
        seed(kept_second),
        seed(current),
        seed(opening ++ created),
    } });
}

fn fuzzRead(_: void, smith: *testing.Smith) !void {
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
