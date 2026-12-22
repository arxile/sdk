// SPDX-License-Identifier: MPL-2.0

//! The form in which a storage keeps a tree: lines of JSON. The first
//! names the form and its version, and every other holds the records of
//! one step, so that a step is kept whole or not at all.

const std = @import("std");
const kernel_zig = @import("kernel");
const protocol = @import("protocol");

const Allocator = std.mem.Allocator;
const Event = protocol.event.Event;
const Io = std.Io;

/// The version this core writes. It counts the forms of a file and is not
/// the version of the protocol.
pub const version: u32 = 1;

/// The bytes of one line at most. A step that takes more is not stored,
/// because it could not be read back. The text of a node grows by up to
/// six times when it is written.
pub const line_len: usize = 64 << 20;

/// What the first line says the file is.
const name: []const u8 = "arxile.tree";

const opening = std.fmt.comptimePrint("{{\"format\":\"{s}\",\"version\":{d}}}\n", .{ name, version });

/// What the memory of one line keeps for the next.
const retained_len: usize = 1 << 20;

pub const AppendError = error{
    /// The change is not stored, and what is read of the tree after is
    /// what it was before.
    NotStored,
};

pub const ReadError = error{
    Damaged,
    /// The storage could not be read, whatever it holds.
    Failed,
    /// The version is above the one this core knows.
    Newer,
    NotFound,
} || Allocator.Error;

/// Writes the records of one step, and before those of the first step the
/// line that opens the log.
pub fn write(writer: *Io.Writer, records: []const Event) Io.Writer.Error!void {
    if (records[0].seq == 1) try writer.writeAll(opening);

    try std.json.Stringify.value(records, .{}, writer);
    try writer.writeByte('\n');
}

/// Hands the steps of a log to `restore`, which is complete after. Returns
/// how many bytes of the log hold whole steps: what follows them is a step
/// that was never acknowledged, and the storage cuts it off.
pub fn replay(gpa: Allocator, source: *Io.Reader, restore: *kernel_zig.Restore) ReadError!u64 {
    var lines: Lines = .init(gpa, source);
    defer lines.deinit();

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    try expectOpening(arena.allocator(), &lines);

    while (try lines.next()) |line| {
        _ = arena.reset(.{ .retain_with_limit = retained_len });

        try restore.take(try parse(arena.allocator(), line));
    }

    try restore.complete();

    return lines.whole;
}

/// The records of the first step, which live in `arena`.
pub fn first(gpa: Allocator, arena: Allocator, source: *Io.Reader) ReadError![]const Event {
    var lines: Lines = .init(gpa, source);
    defer lines.deinit();

    try expectOpening(arena, &lines);

    const line = try lines.next() orelse return error.Damaged;

    // The records point into the line where a text needs no decoding.
    return parse(arena, try arena.dupe(u8, line));
}

fn parse(arena: Allocator, line: []const u8) ReadError![]const Event {
    const records = std.json.parseFromSliceLeaky([]const Event, arena, line, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Damaged,
    };

    return if (records.len == 0) error.Damaged else records;
}

fn expectOpening(arena: Allocator, lines: *Lines) ReadError!void {
    const Opening = struct { format: []const u8, version: u32 };

    const line = try lines.next() orelse return error.Damaged;

    // A newer version may say more in its first line.
    const opened = std.json.parseFromSliceLeaky(Opening, arena, line, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Damaged,
    };

    if (!std.mem.eql(u8, opened.format, name) or opened.version == 0) return error.Damaged;
    if (opened.version > version) return error.Newer;
}

const Lines = struct {
    source: *Io.Reader,
    line: Io.Writer.Allocating,
    /// The bytes of the lines taken so far, their ends included.
    whole: u64 = 0,

    fn init(gpa: Allocator, source: *Io.Reader) Lines {
        return .{ .source = source, .line = .init(gpa) };
    }

    fn deinit(lines: *Lines) void {
        lines.line.deinit();
    }

    /// The next whole line without its end, which holds until the next
    /// call. Null at the end of the log, and before a last line that was
    /// not written to its end: one without the end of a line, or with a
    /// zero byte, which JSON escapes and which stands where a block of a
    /// file was promised and never written.
    fn next(lines: *Lines) ReadError!?[]const u8 {
        lines.line.clearRetainingCapacity();

        const len = lines.source.streamDelimiterLimit(&lines.line.writer, '\n', .limited(line_len + 1)) catch |err| switch (err) {
            error.ReadFailed => return error.Failed,
            // The writer fails only when its allocator does.
            error.WriteFailed => return error.OutOfMemory,
            error.StreamTooLong => return error.Damaged,
        };

        if (try lines.atEnd()) return null;

        lines.source.toss(1);

        const line = lines.line.written();

        if (std.mem.findScalar(u8, line, 0) != null) {
            return if (try lines.atEnd()) null else error.Damaged;
        }

        lines.whole += len + 1;

        return line;
    }

    fn atEnd(lines: *Lines) error{Failed}!bool {
        _ = lines.source.peekByte() catch |err| switch (err) {
            error.EndOfStream => return true,
            error.ReadFailed => return error.Failed,
        };

        return false;
    }
};

/// The records of the current version, a line to each body they can have.
/// Files hold this form, so when a type of the protocol changes it, the
/// form gets a new version here, and `replay` reads the one before as well.
const form =
    \\{tree:tree id,seq:u64,body}
    \\tree.created {participants:[{id:participant id,kind:human|character,name:text}],root:{id:node id,parent:?node id,author:?participant id,parts:[{visibility:<all|only:[participant id]>,content:<text:text>}],created:i64,origin:<plain|copy_of:node id|edit_of:node id>,incomplete:bool,provenance:?{assembler:u32,first:?node id,input:?{estimate:u64,reported:?u64}}}}
    \\chat.created {chat:{id:chat id,name:text,head:node id}}
    \\chat.moved {chat:chat id,head:node id}
    \\node.added {node:{id:node id,parent:?node id,author:?participant id,parts:[{visibility:<all|only:[participant id]>,content:<text:text>}],created:i64,origin:<plain|copy_of:node id|edit_of:node id>,incomplete:bool,provenance:?{assembler:u32,first:?node id,input:?{estimate:u64,reported:?u64}}}}
;

comptime {
    @setEvalBranchQuota(100_000);

    const written = shapeOfRecords();

    if (!std.mem.eql(u8, form, written)) {
        @compileError("a record is no longer written in the form of its version, and is now\n" ++ written);
    }
}

fn shapeOfRecords() []const u8 {
    const Body = protocol.event.Body;

    const event = @typeInfo(Event).@"struct";

    var text: []const u8 = "{";

    for (event.field_names, event.field_types) |field, Field| {
        text = text ++ if (Field == Body) field else field ++ ":" ++ shape(Field) ++ ",";
    }

    text = text ++ "}";

    for (std.enums.values(protocol.event.Name)) |event_name| {
        if (!kernel_zig.durable(event_name)) continue;

        text = text ++ "\n" ++ @tagName(event_name) ++ " " ++ shape(@FieldType(Body, @tagName(event_name)));
    }

    return text;
}

/// How a value of `T` is written, down to the types of JSON and of the ids.
fn shape(comptime T: type) []const u8 {
    if (std.meta.hasFn(T, "jsonStringify")) return @tagName(T.kind) ++ " id";

    switch (@typeInfo(T)) {
        .bool, .int => return @typeName(T),
        .optional => |info| return "?" ++ shape(info.child),
        .pointer => |info| return if (info.child == u8) "text" else "[" ++ shape(info.child) ++ "]",
        .@"enum" => |info| {
            var text: []const u8 = "";

            for (info.field_names, 0..) |field, index| text = text ++ (if (index == 0) "" else "|") ++ field;

            return text;
        },
        .@"struct" => |info| {
            var text: []const u8 = "{";

            for (info.field_names, info.field_types, 0..) |field, Field, index| {
                text = text ++ (if (index == 0) "" else ",") ++ field ++ ":" ++ shape(Field);
            }

            return text ++ "}";
        },
        .@"union" => |info| {
            var text: []const u8 = "<";

            for (info.field_names, info.field_types, 0..) |field, Field, index| {
                text = text ++ (if (index == 0) "" else "|") ++ field;

                if (Field != void) text = text ++ ":" ++ shape(Field);
            }

            return text ++ ">";
        },
        else => @compileError("a record has no form for " ++ @typeName(T)),
    }
}

const testing = std.testing;

const tree: protocol.id.TreeId = .{ .bytes = @splat(0x11) };

const id_text = struct {
    const tree = "11111111-1111-1111-1111-111111111111";
    const root = "22222222-2222-2222-2222-222222222222";
    const chat = "33333333-3333-3333-3333-333333333333";
    const ann = "44444444-4444-4444-4444-444444444444";
};

/// A log of the first version, as its files are for good.
const kept = "{\"format\":\"arxile.tree\",\"version\":1}\n" ++ created ++ said;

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

        const whole = try replay(bench.kernel.gpa, &source, &restore);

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

    var written: Io.Writer.Allocating = .init(arena.allocator());

    for ([_][]const u8{ created, said }) |line| try write(&written.writer, try parse(arena.allocator(), line));

    try testing.expectEqualStrings(kept, written.written());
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

test "the first step of a log is read without the rest" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var source: Io.Reader = .fixed(opening ++ created ++ "what follows is not looked at");

    const records = try first(testing.allocator, arena.allocator(), &source);

    try testing.expectEqual(2, records.len);
    try testing.expectEqualStrings("Ann", records[0].body.@"tree.created".participants[0].name);
    try testing.expectEqualStrings("main", records[1].body.@"chat.created".chat.name);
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

test "arbitrary bytes are read or refused" {
    try testing.fuzz({}, fuzzRead, .{ .corpus = &.{ seed(kept), seed(kept[0 .. kept.len - 9]), seed(opening ++ created) } });
}

/// An input that `fuzzRead` takes apart again: the length, then the bytes.
fn seed(comptime bytes: []const u8) []const u8 {
    const whole = comptime whole: {
        var len: [4]u8 = undefined;

        std.mem.writeInt(u32, &len, bytes.len, .little);

        break :whole len ++ bytes[0..bytes.len].*;
    };

    return &whole;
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
