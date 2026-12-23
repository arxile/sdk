// SPDX-License-Identifier: MPL-2.0

//! The log of a definition: a line holds one version. Removing a version
//! writes the log anew without its line, so that nothing of it is left.

const std = @import("std");
const protocol = @import("protocol");

const log_zig = @import("log.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Kind = protocol.definition.Kind;
const Label = protocol.definition.Label;
const Lines = log_zig.Lines;
const ReadError = log_zig.ReadError;
const Version = protocol.definition.Version;
const VersionId = protocol.id.VersionId;

const form: log_zig.Form = .{ .format = "arxile.definition", .version = 1 };

/// A version, as a storage writes it.
pub const Step = struct {
    version: Version,

    pub const log_form = form;

    /// A definition begins with the version that was made from none.
    pub fn opens(step: Step) bool {
        return step.version.parent == null;
    }

    pub fn write(step: Step, writer: *Io.Writer) Io.Writer.Error!void {
        if (step.opens()) try writer.writeAll(comptime form.opening());

        try std.json.Stringify.value(step.version, .{}, writer);
        try writer.writeByte('\n');
    }
};

/// What is read of a line that nobody asked the body of. The reading ends
/// at the kind, which a body begins with, so that a long history of long
/// bodies takes little more than finding its lines. What is wrong with the
/// rest of a body shows when its version is read.
const Head = struct {
    label: Label,
    kind: Kind,

    fn read(arena: Allocator, line: []const u8) ReadError!Head {
        var scanner: std.json.Scanner = .initCompleteInput(arena, line);

        return take(arena, &scanner) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Damaged,
        };
    }

    fn take(arena: Allocator, scanner: *std.json.Scanner) std.json.ParseError(std.json.Scanner)!Head {
        const info = @typeInfo(Label).@"struct";

        if (try scanner.next() != .object_begin) return error.UnexpectedToken;

        var label: Label = undefined;

        // A version is written with the members of its label first.
        inline for (info.field_names, info.field_types) |name, Field| {
            if (!std.mem.eql(u8, name, try member(arena, scanner))) return error.UnexpectedToken;

            // The name outlives the line.
            @field(label, name) = try std.json.innerParse(Field, arena, scanner, .{
                .allocate = .alloc_always,
                .max_value_len = scanner.input.len,
            });
        }

        while (!std.mem.eql(u8, "body", try member(arena, scanner))) try scanner.skipValue();

        if (try scanner.next() != .object_begin) return error.UnexpectedToken;

        const kind = std.meta.stringToEnum(Kind, try member(arena, scanner)) orelse return error.UnexpectedToken;

        return .{ .label = label, .kind = kind };
    }

    /// The name of the next member of an object, which has one.
    fn member(arena: Allocator, scanner: *std.json.Scanner) std.json.ParseError(std.json.Scanner)![]const u8 {
        return switch (try scanner.nextAlloc(arena, .alloc_if_needed)) {
            .string, .allocated_string => |name| name,
            else => error.UnexpectedToken,
        };
    }
};

/// Reads which versions there are, and one of them whole. What it finds
/// lives in `arena`.
pub const Index = struct {
    arena: Allocator,
    wanted: Wanted = .none,

    pub const Wanted = union(enum) {
        none,
        latest,
        one: VersionId,
    };

    pub const Found = struct {
        kind: Kind,
        /// In the order they were made, and never empty.
        labels: []const Label,
        /// The wanted version, or null when there is none.
        version: ?Version,
    };

    pub fn read(index: Index, lines: *Lines) ReadError!Found {
        const arena = index.arena;

        var kind: ?Kind = null;
        var labels: std.array_hash_map.Auto(VersionId, Label) = .empty;
        // Which version is the latest is known at the end of the log.
        var chosen: std.ArrayList(u8) = .empty;

        try form.expect(arena, lines);

        while (try lines.next()) |line| {
            const head = try Head.read(arena, line);

            if (kind == null) kind = head.kind;
            if (head.kind != kind or !log_zig.legible(head.label)) return error.Damaged;
            if (labels.contains(head.label.id)) return error.Damaged;

            try labels.putNoClobber(arena, head.label.id, head.label);

            const wanted = switch (index.wanted) {
                .none => false,
                .latest => true,
                .one => |id| head.label.id.eql(id),
            };

            if (wanted) {
                chosen.clearRetainingCapacity();
                try chosen.appendSlice(arena, line);
            }
        }

        const version: ?Version = if (chosen.items.len == 0) null else try log_zig.parse(Version, arena, chosen.items, .{});

        if (!log_zig.legible(version)) return error.Damaged;

        return .{ .kind = kind orelse return error.Damaged, .labels = labels.values(), .version = version };
    }
};

/// Copies a log without one version.
pub const Without = struct {
    removed: VersionId,

    pub fn copy(without: Without, gpa: Allocator, lines: *Lines, writer: *Io.Writer) (ReadError || Io.Writer.Error)!void {
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();

        try form.expect(scratch.allocator(), lines);
        try writer.writeAll(comptime form.opening());

        while (try lines.next()) |line| {
            if (try holds(&scratch, line, without.removed)) continue;

            try writer.writeAll(line);
            try writer.writeByte('\n');
        }
    }
};

fn holds(scratch: *std.heap.ArenaAllocator, line: []const u8, version: VersionId) ReadError!bool {
    _ = scratch.reset(.{ .retain_with_limit = log_zig.retained_len });

    const head = try Head.read(scratch.allocator(), line);

    return head.label.id.eql(version);
}

/// A version of the current form, a line to each kind of body. Files hold
/// it, so when a type of the protocol changes it, the form gets a new
/// version here, and the readers take the one before as well.
const written =
    \\{id:version id,parent:?version id,created:i64,name:text,about:{creator:?text,notes:[{language:?text,text:text}],label:?text,tags:[text],sources:[text],created:?i64,modified:?i64,id:?text},body}
    \\card {nickname:?text,description:?text,personality:?text,scenario:?text,greetings:[{id:?element id,text:text,group:bool}],examples:[{id:?element id,text:text}],instructions:{before:?text,after:?text},note:?{text:text,depth:u32,role:assistant|system|user},lorebook:?(lorebook),assets:[{id:?element id,kind:text,name:text,extension:?text,source:<address:text>}]}
    \\lorebook {description:?text,messages:?u32,recursive:?bool,budget:?u32,entries:[{id:?element id,name:?text,comment:?text,enabled:bool,content:text,always:bool,keys:[<plain:text|pattern:{text:text,flags:text}>],filters:[{id:?element id,enabled:bool,said:all|any|none|not_all,keys:[<plain:text|pattern:{text:text,flags:text}>]}],since:?{of:messages|replies,number:u32},every:?{of:messages|replies,number:u32},greeting:?element id,cased:?bool,words:?bool,messages:?u32,chance:?u32,group:?{name:text,weight:?u32,ordered:bool},stays:?u32,rests:?u32,brought:also|never|only,brings:bool,place:?<before|after|depth:{messages:u32,role:assistant|system|user}>,order:?i64,priority:?i64}]}
    \\parameters {temperature:?u32,top_p:?u32,min_p:?u32,frequency_penalty:?i32,presence_penalty:?i32,repetition_penalty:?u32,top_k:?u32,seed:?u64,stop:[text]}
    \\persona {description:?text,lorebook:?(lorebook),assets:[{id:?element id,kind:text,name:text,extension:?text,source:<address:text>}]}
    \\prompt {parts:[{id:?element id,name:?text,enabled:bool,what:<text:{text:text,role:assistant|system|user,gives_way:?before|after}|slot:description|examples|history|lore_after|lore_before|persona|personality|scenario>,depth:?u32,order:?i64}],phrases:{begin:?text,continue:?text,next:?text}}
;

comptime {
    @setEvalBranchQuota(10_000);

    form.expectShape(written, shapeOfVersion());
}

fn shapeOfVersion() []const u8 {
    const Body = protocol.definition.Body;

    const lorebook = log_zig.shape(protocol.definition.Lorebook);

    var text = log_zig.shapeAround(Version, Body);

    for (std.enums.values(Kind)) |kind| {
        var body = log_zig.shape(@FieldType(Body, @tagName(kind)));

        // The book inside a card and a persona is written out once.
        if (kind != .lorebook) {
            if (std.mem.cut(u8, body, lorebook)) |around| body = around[0] ++ "(lorebook)" ++ around[1];
        }

        text = text ++ "\n" ++ @tagName(kind) ++ " " ++ body;
    }

    return text;
}

const testing = std.testing;

const opening = "{\"format\":\"arxile.definition\",\"version\":1}\n";

/// A log of the first version, as its files are for good.
const kept = opening ++ first ++ second;

const first =
    "{\"id\":\"11111111-1111-1111-1111-111111111111\",\"parent\":null,\"created\":1,\"name\":\"Bo\"," ++
    "\"about\":{\"creator\":null,\"notes\":[],\"label\":null,\"tags\":[],\"sources\":[],\"created\":null,\"modified\":null,\"id\":null}," ++
    "\"body\":{\"persona\":{\"description\":\"Tall.\\n\",\"lorebook\":null,\"assets\":[]}}}\n";

const second =
    "{\"id\":\"22222222-2222-2222-2222-222222222222\",\"parent\":\"11111111-1111-1111-1111-111111111111\",\"created\":2,\"name\":\"Бо\"," ++
    "\"about\":{\"creator\":null,\"notes\":[],\"label\":null,\"tags\":[\"tall\"],\"sources\":[],\"created\":null,\"modified\":null,\"id\":null}," ++
    "\"body\":{\"persona\":{\"description\":null,\"lorebook\":null,\"assets\":[]}}}\n";

const one: VersionId = .{ .bytes = @splat(0x11) };
const two: VersionId = .{ .bytes = @splat(0x22) };

/// What an index finds in `bytes`, and how many of them hold whole steps.
fn read(arena: Allocator, wanted: Index.Wanted, bytes: []const u8) ReadError!struct { Index.Found, u64 } {
    const index: Index = .{ .arena = arena, .wanted = wanted };

    var source: Io.Reader = .fixed(bytes);

    var lines: Lines = .init(testing.allocator, &source);
    defer lines.deinit();

    return .{ try index.read(&lines), lines.whole };
}

test "a log of the first version is read, and written again byte for byte" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var again: Io.Writer.Allocating = .init(arena.allocator());

    for ([_]VersionId{ one, two }) |id| {
        // The second is the latest.
        const found, const whole = try read(arena.allocator(), if (id.eql(one)) .{ .one = id } else .latest, kept);

        try testing.expectEqual(kept.len, whole);

        const step: Step = .{ .version = found.version.? };

        try step.write(&again.writer);
    }

    try testing.expectEqualStrings(kept, again.written());
}

test "the index names each version and the kind they share" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    // A version that was not written to its end is passed over.
    for ([_][]const u8{ kept, kept ++ first[0 .. first.len - 1], kept ++ "{\"id\":" }) |bytes| {
        const found, const whole = try read(arena.allocator(), .none, bytes);

        try testing.expectEqual(kept.len, whole);
        try testing.expectEqual(null, found.version);
        try testing.expectEqual(.persona, found.kind);
        try testing.expectEqual(2, found.labels.len);
        try testing.expectEqualStrings("Бо", found.labels[1].name);
        try testing.expectEqual(one, found.labels[1].parent.?);
    }
}

test "a body is read when its version is wanted, and then has to be whole" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const torn = opening ++ first[0 .. first.len - 9] ++ "\n" ++ second;
    const found, _ = try read(arena.allocator(), .none, torn);

    try testing.expectEqual(2, found.labels.len);
    try testing.expectEqual(two, (try read(arena.allocator(), .latest, torn))[0].version.?.id);
    try testing.expectError(error.Damaged, read(arena.allocator(), .{ .one = one }, torn));

    // A name is shown whatever is wanted, and one that is written as its
    // bytes need not hold characters.
    const nameless = opening ++ "{\"id\":\"11111111-1111-1111-1111-111111111111\",\"parent\":null,\"created\":1,\"name\":[255,254],\"body\":{\"persona\":{}}}\n";

    try testing.expectError(error.Damaged, read(arena.allocator(), .none, nameless));
}

test "a log without a version is the rest of it" {
    const cases = [_]struct { VersionId, []const u8 }{ .{ one, opening ++ second }, .{ two, opening ++ first } };

    for (cases) |case| {
        const removed, const rest = case;

        var source: Io.Reader = .fixed(kept);

        var lines: Lines = .init(testing.allocator, &source);
        defer lines.deinit();

        var left: Io.Writer.Allocating = .init(testing.allocator);
        defer left.deinit();

        const without: Without = .{ .removed = removed };

        try without.copy(testing.allocator, &lines, &left.writer);
        try testing.expectEqualStrings(rest, left.written());
    }
}

test "a log that no core wrote is damaged, and one of a newer core is newer" {
    const cases = [_]struct { ReadError, []const u8 }{
        .{ error.Damaged, "" },
        .{ error.Damaged, opening },
        .{ error.Damaged, "{\"format\":\"arxile.tree\",\"version\":1}\n" ++ first },
        .{ error.Newer, "{\"format\":\"arxile.definition\",\"version\":2}\n" ++ first },
        .{ error.Damaged, opening ++ first ++ first },
        .{ error.Damaged, opening ++ "{}\n" },
        .{ error.Damaged, opening ++ "{\"id\":\"11111111-1111-1111-1111-111111111111\",\"parent\":null,\"created\":1,\"name\":\"Bo\",\"body\":{\"spell\":{}}}\n" },
        .{ error.Damaged, opening ++ "{\"id\":\"11111111-1111-1111-1111-111111111111\",\"parent\":null,\"created\":1,\"name\":\"Bo\",\"body\":{}}\n" },
        // Every version is of one kind.
        .{ error.Damaged, opening ++ first ++ "{\"id\":\"22222222-2222-2222-2222-222222222222\",\"parent\":null,\"created\":1,\"name\":\"Bo\",\"body\":{\"card\":{}}}\n" },
        // A text that is written as its bytes and holds no characters.
        .{ error.Damaged, opening ++ "{\"id\":\"11111111-1111-1111-1111-111111111111\",\"parent\":null,\"created\":1,\"name\":\"Bo\",\"body\":{\"persona\":{\"description\":[255,254]}}}\n" },
    };

    for (cases, 0..) |case, number| {
        errdefer std.debug.print("case {d}\n", .{number});

        const expected, const bytes = case;

        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();

        try testing.expectError(expected, read(arena.allocator(), .latest, bytes));
    }
}

test "arbitrary bytes are read as a definition or refused" {
    try testing.fuzz({}, fuzzRead, .{ .corpus = &.{ log_zig.seed(kept), log_zig.seed(opening ++ first) } });
}

fn fuzzRead(_: void, smith: *testing.Smith) !void {
    var buffer: [4096]u8 = undefined;

    const bytes = buffer[0..smith.slice(&buffer)];

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const found, const whole = read(arena.allocator(), .none, bytes) catch return;

    try testing.expect(whole <= bytes.len);

    for (found.labels) |label| {
        // A body is read only when it is wanted, so a version may still
        // be damaged.
        const one_found, _ = read(arena.allocator(), .{ .one = label.id }, bytes) catch continue;

        try testing.expectEqual(label.id, one_found.version.?.id);
    }
}
