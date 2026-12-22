// SPDX-License-Identifier: MPL-2.0

//! The log of a definition: a line holds one version. Removing a version
//! writes the log anew without its line, so that nothing of it is left.

const std = @import("std");
const kernel_zig = @import("kernel");
const protocol = @import("protocol");

const log_zig = @import("log.zig");

const Allocator = std.mem.Allocator;
const DefinitionId = protocol.id.DefinitionId;
const Io = std.Io;
const Kind = protocol.definition.Kind;
const Label = protocol.definition.Label;
const Lines = log_zig.Lines;
const ReadError = log_zig.ReadError;
const Version = protocol.definition.Version;
const VersionId = protocol.id.VersionId;

const form: log_zig.Form = .{ .name = "arxile.definition", .version = 1 };

/// A version, as a storage writes it.
pub const Step = struct {
    added: kernel_zig.Change.Added,

    pub fn opens(step: Step) bool {
        return step.added.first;
    }

    pub fn write(step: Step, writer: *Io.Writer) Io.Writer.Error!void {
        if (step.opens()) try writer.writeAll(comptime form.opening());

        try std.json.Stringify.value(step.added.version, .{}, writer);
        try writer.writeByte('\n');
    }
};

/// The kind of a body, which is all that is read of it.
const Tag = struct {
    kind: Kind,

    pub fn jsonParse(allocator: Allocator, source: anytype, options: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!Tag {
        if (try source.next() != .object_begin) return error.UnexpectedToken;

        const kind = std.meta.stringToEnum(Kind, switch (try source.nextAllocMax(allocator, .alloc_if_needed, options.max_value_len.?)) {
            .string, .allocated_string => |name| name,
            else => return error.UnexpectedToken,
        }) orelse return error.UnknownField;

        try source.skipValue();

        if (try source.next() != .object_end) return error.UnexpectedToken;

        return .{ .kind = kind };
    }
};

/// What is read of a line that nobody asked the body of.
const Head = struct {
    id: VersionId,
    parent: ?VersionId,
    created: i64,
    name: []const u8,
    body: Tag,

    fn label(head: Head) Label {
        return .{ .id = head.id, .parent = head.parent, .created = head.created, .name = head.name };
    }
};

/// Reads which versions there are, and one of them whole. What it finds
/// lives in `arena`.
pub const Index = struct {
    gpa: Allocator,
    arena: Allocator,
    wanted: Wanted = .none,
    kind: Kind = undefined,
    labels: std.ArrayList(Label) = .empty,
    /// The wanted version, or null when there is none.
    found: ?Version = null,

    pub const Wanted = union(enum) {
        none,
        latest,
        one: VersionId,
    };

    pub fn read(index: *Index, source: *Io.Reader) ReadError!u64 {
        var lines: Lines = .init(index.gpa, source);
        defer lines.deinit();

        var seen: std.array_hash_map.Auto(VersionId, void) = .empty;
        defer seen.deinit(index.gpa);

        // Which version is the latest is known at the end of the log.
        var chosen: std.ArrayList(u8) = .empty;
        defer chosen.deinit(index.gpa);

        try form.expect(index.arena, &lines);

        while (try lines.next()) |line| {
            // The name outlives the line.
            const head = try log_zig.parse(Head, index.arena, line, .{ .allocate = .alloc_always, .ignore_unknown_fields = true });

            const label = head.label();

            if (index.labels.items.len == 0) index.kind = head.body.kind;
            if (head.body.kind != index.kind or !log_zig.legible(label)) return error.Damaged;
            if ((try seen.getOrPut(index.gpa, head.id)).found_existing) return error.Damaged;

            try index.labels.append(index.arena, label);

            const wanted = switch (index.wanted) {
                .none => false,
                .latest => true,
                .one => |id| head.id.eql(id),
            };

            if (wanted) {
                chosen.clearRetainingCapacity();
                try chosen.appendSlice(index.gpa, line);
            }
        }

        if (index.labels.items.len == 0) return error.Damaged;

        if (chosen.items.len != 0) {
            const version = try log_zig.parse(Version, index.arena, try index.arena.dupe(u8, chosen.items), .{});

            if (!log_zig.legible(version)) return error.Damaged;

            index.found = version;
        }

        return lines.whole;
    }
};

/// Copies a log without one version.
pub const Without = struct {
    gpa: Allocator,
    removed: VersionId,

    pub fn copy(without: Without, source: *Io.Reader, writer: *Io.Writer) (ReadError || Io.Writer.Error)!void {
        var lines: Lines = .init(without.gpa, source);
        defer lines.deinit();

        var scratch: std.heap.ArenaAllocator = .init(without.gpa);
        defer scratch.deinit();

        try form.expect(scratch.allocator(), &lines);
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

    const head = try log_zig.parse(Head, scratch.allocator(), line, .{ .ignore_unknown_fields = true });

    return head.id.eql(version);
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
    @setEvalBranchQuota(1_000_000);

    const now = shapeOfVersion();

    if (!std.mem.eql(u8, written, now)) {
        @compileError("a version is no longer written in its form, and is now\n" ++ now);
    }
}

fn shapeOfVersion() []const u8 {
    const Body = protocol.definition.Body;

    const version = @typeInfo(Version).@"struct";
    const lorebook = log_zig.shape(protocol.definition.Lorebook);

    var text: []const u8 = "{";

    for (version.field_names, version.field_types) |field, Field| {
        text = text ++ if (Field == Body) field else field ++ ":" ++ log_zig.shape(Field) ++ ",";
    }

    text = text ++ "}";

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

test "a log of the first version is read, and written again byte for byte" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var again: Io.Writer.Allocating = .init(arena.allocator());

    for ([_]VersionId{ one, two }) |id| {
        var source: Io.Reader = .fixed(kept);

        // The second is the latest.
        var index: Index = .{
            .gpa = testing.allocator,
            .arena = arena.allocator(),
            .wanted = if (id.eql(one)) .{ .one = id } else .latest,
        };

        try testing.expectEqual(kept.len, try index.read(&source));

        const step: Step = .{ .added = .{ .definition = undefined, .first = id.eql(one), .version = index.found.? } };

        try step.write(&again.writer);
    }

    try testing.expectEqualStrings(kept, again.written());
}

test "the index names each version and the kind they share" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    // A version that was not written to its end is passed over.
    for ([_][]const u8{ kept, kept ++ first[0 .. first.len - 1], kept ++ "{\"id\":" }) |bytes| {
        var source: Io.Reader = .fixed(bytes);
        var index: Index = .{ .gpa = testing.allocator, .arena = arena.allocator() };

        try testing.expectEqual(kept.len, try index.read(&source));
        try testing.expectEqual(null, index.found);
        try testing.expectEqual(.persona, index.kind);
        try testing.expectEqual(2, index.labels.items.len);
        try testing.expectEqualStrings("Бо", index.labels.items[1].name);
        try testing.expectEqual(one, index.labels.items[1].parent.?);
    }
}

test "a log without a version is the rest of it" {
    const cases = [_]struct { VersionId, []const u8 }{ .{ one, opening ++ second }, .{ two, opening ++ first } };

    for (cases) |case| {
        const removed, const rest = case;

        var source: Io.Reader = .fixed(kept);

        var left: Io.Writer.Allocating = .init(testing.allocator);
        defer left.deinit();

        const without: Without = .{ .gpa = testing.allocator, .removed = removed };

        try without.copy(&source, &left.writer);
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

        var source: Io.Reader = .fixed(bytes);
        var index: Index = .{ .gpa = testing.allocator, .arena = arena.allocator(), .wanted = .latest };

        try testing.expectError(expected, index.read(&source));
    }
}

test "arbitrary bytes are read as a definition or refused" {
    try testing.fuzz({}, fuzzRead, .{ .corpus = &.{ log_zig.seed(kept), log_zig.seed(opening ++ first) } });
}

fn fuzzRead(context: void, smith: *testing.Smith) !void {
    _ = context;

    var buffer: [4096]u8 = undefined;

    const bytes = buffer[0..smith.slice(&buffer)];

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var source: Io.Reader = .fixed(bytes);
    var index: Index = .{ .gpa = testing.allocator, .arena = arena.allocator() };

    const whole = index.read(&source) catch return;

    try testing.expect(whole <= bytes.len);

    for (index.labels.items) |label| {
        var again: Io.Reader = .fixed(bytes);
        var whole_one: Index = .{ .gpa = testing.allocator, .arena = arena.allocator(), .wanted = .{ .one = label.id } };

        // A body is read only when it is wanted, so a version may still
        // be damaged.
        _ = whole_one.read(&again) catch continue;

        try testing.expectEqual(label.id, whole_one.found.?.id);
    }
}
