// SPDX-License-Identifier: MPL-2.0

//! The storage: where the changes of the trees are kept. This one keeps
//! them in memory, for a core that runs without a disk.

const std = @import("std");
const protocol = @import("protocol");

const Allocator = std.mem.Allocator;

pub const Memory = struct {
    gpa: Allocator,
    /// The most bytes the log holds.
    capacity: usize,
    /// The records in the order they were stored, each a line of JSON.
    log: std.ArrayList(u8) = .empty,

    pub const Error = error{NoSpace} || Allocator.Error;

    pub fn init(gpa: Allocator, capacity: usize) Memory {
        return .{ .gpa = gpa, .capacity = capacity };
    }

    pub fn deinit(storage: *Memory) void {
        storage.log.deinit(storage.gpa);
    }

    /// Stores the records of one step, all of them or none. `arena` holds
    /// their written form until they are stored.
    pub fn append(storage: *Memory, arena: Allocator, records: []const protocol.event.Event) Error!void {
        if (records.len == 0) return;

        var written: std.Io.Writer.Allocating = .init(arena);

        for (records) |record| {
            // The writer fails only when its allocator does.
            std.json.Stringify.value(record, .{}, &written.writer) catch return error.OutOfMemory;
            written.writer.writeByte('\n') catch return error.OutOfMemory;
        }

        const lines = written.writer.buffered();

        if (lines.len > storage.capacity - storage.log.items.len) return error.NoSpace;

        try storage.log.appendSlice(storage.gpa, lines);
    }
};

const testing = std.testing;

fn moved(seq: u64) protocol.event.Event {
    return .{
        .tree = .{ .bytes = @splat(0x11) },
        .seq = seq,
        .body = .{ .@"chat.moved" = .{ .chat = .{ .bytes = @splat(0x22) }, .head = .{ .bytes = @splat(0x33) } } },
    };
}

const line_of_first =
    "{\"tree\":\"11111111-1111-1111-1111-111111111111\",\"seq\":1,\"body\":{\"chat.moved\":{" ++
    "\"chat\":\"22222222-2222-2222-2222-222222222222\",\"head\":\"33333333-3333-3333-3333-333333333333\"}}}\n";

test "the records of a step are stored in their order, a line each" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var storage: Memory = .init(testing.allocator, 1 << 10);
    defer storage.deinit();

    try storage.append(arena.allocator(), &.{ moved(1), moved(2) });

    try testing.expectStringStartsWith(storage.log.items, line_of_first);
    try testing.expectEqual(@as(usize, 2), std.mem.countScalar(u8, storage.log.items, '\n'));
}

test "a step that does not fit is stored in no part" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var storage: Memory = .init(testing.allocator, line_of_first.len + 1);
    defer storage.deinit();

    try testing.expectError(error.NoSpace, storage.append(arena.allocator(), &.{ moved(1), moved(2) }));
    try testing.expectEqual(@as(usize, 0), storage.log.items.len);

    try storage.append(arena.allocator(), &.{moved(1)});

    try testing.expectEqualStrings(line_of_first, storage.log.items);
}
