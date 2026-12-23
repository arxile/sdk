// SPDX-License-Identifier: MPL-2.0

//! What every log of a storage is: lines of JSON. The first names the form
//! of the log and its version, and every other holds one step, so that a
//! step is kept whole or not at all. `tree.zig` and `definition.zig` say
//! what a step is.

const std = @import("std");

const Allocator = std.mem.Allocator;
const Io = std.Io;

/// The bytes of one line at most. A step that takes more is not stored,
/// because it could not be read back.
pub const line_len: usize = 64 << 20;

/// The bytes that one byte of a text takes at most when it is written: a
/// control character becomes its code.
pub const escape_len: usize = "\\u0001".len;

/// What the memory of one line keeps for the next.
pub const retained_len: usize = 1 << 20;

pub const AppendError = error{
    /// The change is not stored, and what is read of the log after is what
    /// it was before.
    NotStored,
};

/// What a listing fails with. A log in it that cannot be read is no failure
/// of the others.
pub const ListError = error{
    /// The storage could not be read, whatever it holds.
    Failed,
} || Allocator.Error;

pub const ReadError = error{
    Damaged,
    /// The version is above the one this core knows.
    Newer,
    NotFound,
} || ListError;

/// What the first line of a log says, as its JSON has it.
pub const Form = struct {
    format: []const u8,
    /// Counts the forms of one kind of log. It is not the version of the
    /// protocol.
    version: u32,

    /// The first line of a log that begins now, with its end.
    pub fn opening(comptime form: Form) []const u8 {
        return form.openings()[form.version - 1];
    }

    /// The first line of each version that this core reads, from the first
    /// to its own. They are of one length, since a file of an older version
    /// is given the newest in its place.
    pub fn openings(comptime form: Form) [form.version][]const u8 {
        // Each line is formatted anew.
        @setEvalBranchQuota(10_000 * form.version);

        var lines: [form.version][]const u8 = undefined;

        for (&lines, 1..) |*line, version| {
            const older: Form = .{ .format = form.format, .version = version };

            line.* = std.fmt.comptimePrint("{f}\n", .{std.json.fmt(older, .{})});

            if (line.len != lines[0].len) @compileError("a file of `" ++ form.format ++ "` has no room for a longer first line");
        }

        return lines;
    }

    /// Fails the build when `now`, the shape of what the log holds, is not
    /// `written`, the one its files have. Such a change is a new version.
    pub fn expectShape(comptime form: Form, comptime written: []const u8, comptime now: []const u8) void {
        if (!std.mem.eql(u8, written, now)) {
            @compileError("`" ++ form.format ++ "` is no longer written in the form of its version, and is now\n" ++ now);
        }
    }

    /// Takes the first line, which has to be of this form.
    pub fn expect(comptime form: Form, arena: Allocator, lines: *Lines) ReadError!void {
        const line = try lines.next() orelse return error.Damaged;

        for (comptime form.openings()) |known| {
            if (std.mem.eql(u8, line, known[0 .. known.len - 1])) return;
        }

        // A newer version may say more in its first line.
        const opened = try parse(Form, arena, line, .{ .ignore_unknown_fields = true });

        return if (std.mem.eql(u8, opened.format, form.format) and opened.version > form.version) error.Newer else error.Damaged;
    }
};

/// The value of a line. It points into the line where a text needs no
/// decoding.
pub fn parse(comptime T: type, arena: Allocator, line: []const u8, options: std.json.ParseOptions) ReadError!T {
    return std.json.parseFromSliceLeaky(T, arena, line, options) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Damaged,
    };
}

/// Whether every text in a value holds characters. The parser takes a text
/// written as an array of its bytes, which need not be.
pub fn legible(value: anytype) bool {
    const T = @TypeOf(value);

    if (std.meta.hasFn(T, "jsonStringify")) return true;

    switch (@typeInfo(T)) {
        .bool, .@"enum", .int, .void => return true,
        .optional => return if (value) |present| legible(present) else true,
        .pointer => |info| {
            if (info.child == u8) return std.unicode.utf8ValidateSlice(value);

            for (value) |element| {
                if (!legible(element)) return false;
            }

            return true;
        },
        .@"struct" => |info| {
            inline for (info.field_names) |name| {
                if (!legible(@field(value, name))) return false;
            }

            return true;
        },
        .@"union" => switch (value) {
            inline else => |payload| return legible(payload),
        },
        else => @compileError("a log has no form for " ++ @typeName(T)),
    }
}

pub const Lines = struct {
    source: *Io.Reader,
    line: Io.Writer.Allocating,
    /// The bytes of the lines taken so far, their ends included. What
    /// follows them once `next` returned null is a step that was never
    /// acknowledged, and the storage cuts it off.
    whole: u64 = 0,

    pub fn init(gpa: Allocator, source: *Io.Reader) Lines {
        return .{ .source = source, .line = .init(gpa) };
    }

    pub fn deinit(lines: *Lines) void {
        lines.line.deinit();
    }

    /// The next whole line without its end, which holds until the next
    /// call. Null at the end of the log, and before a last line that was
    /// not written to its end: one without the end of a line, or with a
    /// zero byte, which JSON escapes and which stands where a block of a
    /// file was promised and never written.
    pub fn next(lines: *Lines) ReadError!?[]const u8 {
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

/// How a value of `T` is written, down to the types of JSON and of the
/// ids. The form of a log is compared with it while the core compiles, so
/// that no type of the protocol changes a file unseen.
pub fn shape(comptime T: type) []const u8 {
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
        .@"struct" => return shapeAround(T, void),
        .@"union" => |info| {
            var text: []const u8 = "<";

            for (info.field_names, info.field_types, 0..) |field, Field, index| {
                text = text ++ (if (index == 0) "" else "|") ++ field;

                if (Field != void) text = text ++ ":" ++ shape(Field);
            }

            return text ++ ">";
        },
        else => @compileError("a log has no form for " ++ @typeName(T)),
    }
}

/// As `shape`, for a struct whose member of type `Body` has many forms.
/// That member is named alone, and the caller writes a line for each form.
pub fn shapeAround(comptime T: type, comptime Body: type) []const u8 {
    const info = @typeInfo(T).@"struct";

    var text: []const u8 = "{";

    for (info.field_names, info.field_types, 0..) |field, Field, index| {
        text = text ++ (if (index == 0) "" else ",") ++ field;

        if (Field != Body) text = text ++ ":" ++ shape(Field);
    }

    return text ++ "}";
}

/// An input for a fuzz test that takes a slice: the length, then the
/// bytes.
pub fn seed(comptime bytes: []const u8) []const u8 {
    const len = comptime std.mem.toBytes(std.mem.nativeToLittle(u32, bytes.len));

    return comptime len ++ bytes;
}
