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
        const opens = step.opens();

        // The first step makes a log that is not there, and every other
        // adds to one that is.
        if (opens == memory.logs.contains(key)) return error.NotStored;
        if (opens) memory.logs.put(gpa, key, .empty) catch return error.NotStored;

        const log = memory.logs.getPtr(key).?;
        const before = log.items.len;

        var writer: Io.Writer.Allocating = .fromArrayList(gpa, log);

        const written = step.write(&writer.writer);

        log.* = writer.toArrayList();

        const grown = log.items.len - before;
        const fits = grown <= log_zig.line_len and grown <= memory.capacity - memory.size;

        if (std.meta.isError(written) or !fits) {
            log.shrinkRetainingCapacity(before);

            if (opens) {
                log.deinit(gpa);
                _ = memory.logs.orderedRemove(key);
            }

            return error.NotStored;
        }

        memory.size += grown;
    }

    pub fn read(memory: *const Memory, key: Key, reader: anytype) ReadError!void {
        const log = memory.logs.get(key) orelse return error.NotFound;

        var source: Io.Reader = .fixed(log.items);

        // A log in memory holds whole steps only.
        _ = try reader.read(&source);
    }

    /// A log in memory is read alike for a look and for good.
    pub const glance = read;

    pub fn rewrite(memory: *Memory, key: Key, editor: anytype) AppendError!void {
        const log = memory.logs.getPtr(key) orelse return error.NotStored;

        var source: Io.Reader = .fixed(log.items);

        var writer: Io.Writer.Allocating = .init(memory.gpa);
        defer writer.deinit();

        editor.copy(&source, &writer.writer) catch return error.NotStored;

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
            if (key.shelf == shelf) try found.append(arena, key);
        }

        return found.items;
    }
};
