// SPDX-License-Identifier: MPL-2.0

//! A storage that keeps the logs in memory, for a core that runs without
//! a disk. What it holds ends with the process.

const std = @import("std");

const log_zig = @import("log.zig");
const storage_zig = @import("../storage.zig");

const Allocator = std.mem.Allocator;
const AppendError = log_zig.AppendError;
const Io = std.Io;
const Key = storage_zig.Key;
const ReadError = log_zig.ReadError;
const Shelf = storage_zig.Shelf;

pub const Memory = struct {
    gpa: Allocator,
    /// The most bytes the logs hold together.
    capacity: usize,
    /// The bytes they hold.
    size: usize = 0,
    logs: std.array_hash_map.Auto(Key, std.ArrayList(u8)) = .empty,

    pub fn init(gpa: Allocator, capacity: usize) Memory {
        return .{ .gpa = gpa, .capacity = capacity };
    }

    pub fn deinit(memory: *Memory) void {
        for (memory.logs.values()) |*log| log.deinit(memory.gpa);

        memory.logs.deinit(memory.gpa);
    }

    pub fn append(memory: *Memory, key: Key, step: anytype) AppendError!void {
        const gpa = memory.gpa;
        const held = memory.logs.getPtr(key);

        // The first step makes a log that is not there, and every other
        // adds to one that is.
        if (step.opens() == (held != null)) return error.NotStored;

        var writer: Io.Writer.Allocating = .init(gpa);
        defer writer.deinit();

        step.write(&writer.writer) catch return error.NotStored;

        const grown = writer.written().len;

        if (grown > log_zig.line_len or grown > memory.capacity - memory.size) return error.NotStored;

        if (held) |log| {
            log.appendSlice(gpa, writer.written()) catch return error.NotStored;
        } else {
            memory.logs.ensureUnusedCapacity(gpa, 1) catch return error.NotStored;
            memory.logs.putAssumeCapacityNoClobber(key, writer.toArrayList());
        }

        memory.size += grown;
    }

    /// Returns what `reader` finds in a log, which holds whole steps only.
    pub fn read(memory: *const Memory, key: Key, reader: anytype) ReadError!@TypeOf(reader).Found {
        const log = memory.logs.get(key) orelse return error.NotFound;

        var source: Io.Reader = .fixed(log.items);

        var lines: log_zig.Lines = .init(memory.gpa, &source);
        defer lines.deinit();

        return reader.read(&lines);
    }

    /// A log in memory is read alike for a look and for good.
    pub const glance = read;

    pub fn rewrite(memory: *Memory, key: Key, editor: anytype) AppendError!void {
        const log = memory.logs.getPtr(key) orelse return error.NotStored;

        var source: Io.Reader = .fixed(log.items);

        var lines: log_zig.Lines = .init(memory.gpa, &source);
        defer lines.deinit();

        var writer: Io.Writer.Allocating = .init(memory.gpa);
        defer writer.deinit();

        editor.copy(memory.gpa, &lines, &writer.writer) catch return error.NotStored;

        memory.size -= log.items.len;
        log.deinit(memory.gpa);
        log.* = writer.toArrayList();
        memory.size += log.items.len;
    }

    pub fn remove(memory: *Memory, key: Key) AppendError!void {
        var entry = memory.logs.fetchOrderedRemove(key) orelse return;

        memory.size -= entry.value.items.len;
        entry.value.deinit(memory.gpa);
    }

    /// The logs of one shelf, in no order.
    pub fn list(memory: *const Memory, arena: Allocator, shelf: Shelf) Allocator.Error![]Key {
        var found: std.ArrayList(Key) = .empty;

        for (memory.logs.keys()) |key| {
            if (key == shelf) try found.append(arena, key);
        }

        return found.items;
    }
};
