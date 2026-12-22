// SPDX-License-Identifier: MPL-2.0

//! A storage that keeps the logs in memory, for a core that runs without
//! a disk. What it holds ends with the process.

const std = @import("std");
const kernel_zig = @import("kernel");
const protocol = @import("protocol");

const log_zig = @import("log.zig");

const Allocator = std.mem.Allocator;
const Event = protocol.event.Event;
const Io = std.Io;
const TreeId = protocol.id.TreeId;

pub const Memory = struct {
    gpa: Allocator,
    /// The most bytes the logs hold together.
    capacity: usize,
    /// The bytes they hold.
    size: usize = 0,
    logs: std.array_hash_map.Auto(TreeId, std.ArrayList(u8)) = .empty,

    pub fn init(gpa: Allocator, capacity: usize) Memory {
        return .{ .gpa = gpa, .capacity = capacity };
    }

    pub fn deinit(memory: *Memory) void {
        for (memory.logs.values()) |*log| log.deinit(memory.gpa);

        memory.logs.deinit(memory.gpa);
    }

    pub fn append(memory: *Memory, records: []const Event) log_zig.AppendError!void {
        const gpa = memory.gpa;
        const tree = records[0].tree;
        const opens = records[0].seq == 1;

        // The first step makes a log that is not there, and every other
        // adds to one that is.
        if (opens == memory.logs.contains(tree)) return error.NotStored;
        if (opens) memory.logs.put(gpa, tree, .empty) catch return error.NotStored;

        const log = memory.logs.getPtr(tree).?;
        const before = log.items.len;

        var writer: Io.Writer.Allocating = .fromArrayList(gpa, log);

        const written = log_zig.write(&writer.writer, records);

        log.* = writer.toArrayList();

        const grown = log.items.len - before;

        if (std.meta.isError(written) or grown > memory.capacity - memory.size) {
            log.shrinkRetainingCapacity(before);

            if (opens) {
                log.deinit(gpa);
                _ = memory.logs.orderedRemove(tree);
            }

            return error.NotStored;
        }

        memory.size += grown;
    }

    pub fn load(memory: *const Memory, restore: *kernel_zig.Restore) log_zig.ReadError!void {
        const log = memory.logs.get(restore.id) orelse return error.NotFound;

        var source: Io.Reader = .fixed(log.items);

        // A log in memory holds whole steps only.
        _ = try log_zig.replay(memory.gpa, &source, restore);
    }

    pub fn first(memory: *const Memory, arena: Allocator, tree: TreeId) log_zig.ReadError![]const Event {
        const log = memory.logs.get(tree) orelse return error.NotFound;

        var source: Io.Reader = .fixed(log.items);

        return log_zig.first(memory.gpa, arena, &source);
    }

    /// The trees that have a log, in no order.
    pub fn list(memory: *const Memory, arena: Allocator) Allocator.Error![]TreeId {
        return arena.dupe(TreeId, memory.logs.keys());
    }
};
