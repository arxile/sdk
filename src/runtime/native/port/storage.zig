// SPDX-License-Identifier: MPL-2.0

//! The storage: where the changes of the trees are kept, a log for each
//! tree. A host chooses one at its start.

const std = @import("std");
const kernel_zig = @import("kernel");
const protocol = @import("protocol");

const log_zig = @import("storage/log.zig");

pub const Files = @import("storage/files.zig").Files;
pub const Memory = @import("storage/memory.zig").Memory;

pub const AppendError = log_zig.AppendError;
pub const ReadError = log_zig.ReadError;

const Allocator = std.mem.Allocator;
const Event = protocol.event.Event;
const TreeId = protocol.id.TreeId;
const TreeList = protocol.command.Reply.TreeList;

pub const Storage = union(enum) {
    memory: Memory,
    files: Files,

    pub fn deinit(storage: *Storage) void {
        switch (storage.*) {
            inline else => |*chosen| chosen.deinit(),
        }
    }

    /// Stores the records of one step, all of them or none. They are those
    /// of one tree, which was created or loaded before, unless the step is
    /// its first.
    pub fn append(storage: *Storage, records: []const Event) AppendError!void {
        if (records.len == 0) return;

        switch (storage.*) {
            inline else => |*chosen| try chosen.append(records),
        }
    }

    /// Hands the steps of a tree to `restore`, which the caller commits. A
    /// step at the end of the log that was never acknowledged is gone from
    /// it after.
    pub fn load(storage: *Storage, restore: *kernel_zig.Restore) ReadError!void {
        switch (storage.*) {
            inline else => |*chosen| try chosen.load(restore),
        }
    }

    /// What the storage holds, for a client to choose from. It takes the
    /// first step of each tree, which names its participants and chats, and
    /// lives in `arena`.
    pub fn list(storage: *Storage, arena: Allocator) ReadError!TreeList {
        const ids = switch (storage.*) {
            inline else => |*chosen| try chosen.list(arena),
        };

        std.mem.sortUnstable(TreeId, ids, {}, precedes);

        var trees: std.ArrayList(TreeList.Listed) = .empty;
        var unreadable: std.ArrayList(TreeList.Unreadable) = .empty;

        for (ids) |id| {
            if (storage.glance(arena, id)) |listed| {
                try trees.append(arena, listed);
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // Its creation was refused, and it is removed only now.
                error.NotFound => {},
                else => |other| try unreadable.append(arena, .{ .tree = id, .code = code(other) }),
            }
        }

        return .{ .trees = trees.items, .unreadable = unreadable.items };
    }

    fn glance(storage: *Storage, arena: Allocator, id: TreeId) ReadError!TreeList.Listed {
        const records = switch (storage.*) {
            inline else => |*chosen| try chosen.first(arena, id),
        };

        if (!records[0].tree.eql(id) or records[0].body != .@"tree.created") return error.Damaged;

        const participants = records[0].body.@"tree.created".participants;

        var chats: std.ArrayList(TreeList.Listed.Chat) = .empty;

        for (records[1..]) |record| {
            if (record.body != .@"chat.created") continue;

            const chat = record.body.@"chat.created".chat;

            try chats.append(arena, .{ .id = chat.id, .name = chat.name });
        }

        // The parser takes a text written as an array of its bytes, which
        // need not be characters.
        for (participants) |participant| {
            if (!std.unicode.utf8ValidateSlice(participant.name)) return error.Damaged;
        }

        for (chats.items) |chat| {
            if (!std.unicode.utf8ValidateSlice(chat.name)) return error.Damaged;
        }

        return .{ .tree = id, .participants = participants, .chats = chats.items };
    }
};

/// How a client is told that a tree cannot be read.
pub fn code(err: ReadError) protocol.failure.Code {
    return switch (err) {
        error.Damaged => .damaged,
        error.Failed, error.OutOfMemory => .failed,
        error.Newer => .newer,
        error.NotFound => .not_found,
    };
}

/// An id begins with the time it was made at.
fn precedes(context: void, a: TreeId, b: TreeId) bool {
    _ = context;

    return std.mem.lessThan(u8, &a.bytes, &b.bytes);
}

const testing = std.testing;

const early: TreeId = .{ .bytes = @splat(0x11) };
const late: TreeId = .{ .bytes = @splat(0x12) };
const node_id: protocol.id.NodeId = .{ .bytes = @splat(0x55) };

/// The two steps of a tree whose ids follow from its own.
fn steps(comptime tree: TreeId) [2][]const Event {
    const root: protocol.id.NodeId = .{ .bytes = tree.bytes };
    const chat: protocol.id.ChatId = .{ .bytes = tree.bytes };
    const ann: protocol.id.ParticipantId = .{ .bytes = tree.bytes };

    return .{
        &.{
            .{ .tree = tree, .seq = 1, .body = .{ .@"tree.created" = .{
                .participants = &.{.{ .id = ann, .kind = .human, .name = "Ann" }},
                .root = .{
                    .id = root,
                    .parent = null,
                    .author = null,
                    .parts = &.{},
                    .created = 1,
                    .origin = .plain,
                    .incomplete = false,
                },
            } } },
            .{ .tree = tree, .seq = 2, .body = .{ .@"chat.created" = .{ .chat = .{ .id = chat, .name = "main", .head = root } } } },
        },
        &.{
            .{ .tree = tree, .seq = 3, .body = .{ .@"node.added" = .{ .node = .{
                .id = node_id,
                .parent = root,
                .author = ann,
                .parts = &.{.{ .visibility = .all, .content = .{ .text = "Hello." } }},
                .created = 2,
                .origin = .plain,
                .incomplete = false,
            } } } },
            .{ .tree = tree, .seq = 4, .body = .{ .@"chat.moved" = .{ .chat = chat, .head = node_id } } },
        },
    };
}

/// Reads a tree into a kernel of its own and returns the number of its
/// last change.
fn changes(storage: *Storage, tree: TreeId) !u64 {
    var kernel: kernel_zig.Kernel = .init(testing.allocator, .{}, undefined);
    defer kernel.deinit();

    var restore: kernel_zig.Restore = .init(&kernel, tree);
    defer restore.deinit();

    try storage.load(&restore);
    try restore.commit();

    return kernel.trees.get(tree).?.seq;
}

/// What every storage does alike.
fn expectKept(storage: *Storage) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const first, const second = comptime steps(late);

    try testing.expectError(error.NotFound, changes(storage, late));
    try testing.expectError(error.NotStored, storage.append(second));

    try storage.append(&.{});
    try storage.append(first);
    try testing.expectEqual(2, try changes(storage, late));

    try storage.append(second);
    try testing.expectEqual(4, try changes(storage, late));

    // A tree does not take the place of another.
    try testing.expectError(error.NotStored, storage.append(first));
    try testing.expectEqual(4, try changes(storage, late));

    try storage.append((comptime steps(early))[0]);

    const listed = try storage.list(arena.allocator());

    try testing.expectEqual(2, listed.trees.len);
    try testing.expectEqual(0, listed.unreadable.len);
    try testing.expectEqual(early, listed.trees[0].tree);
    try testing.expectEqual(late, listed.trees[1].tree);
    try testing.expectEqualStrings("Ann", listed.trees[1].participants[0].name);
    try testing.expectEqualStrings("main", listed.trees[1].chats[0].name);
}

test "a storage in memory keeps the steps of each tree" {
    var storage: Storage = .{ .memory = .init(testing.allocator, 1 << 20) };
    defer storage.deinit();

    try expectKept(&storage);
}

test "a storage of files keeps the steps of each tree, and keeps them for the next" {
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    {
        var storage: Storage = .{ .files = try .init(testing.allocator, io, tmp.dir, "data") };
        defer storage.deinit();

        try expectKept(&storage);
    }

    var storage: Storage = .{ .files = try .init(testing.allocator, io, tmp.dir, "data") };
    defer storage.deinit();

    try testing.expectEqual(4, try changes(&storage, late));
    try testing.expectEqual(2, try changes(&storage, early));
}

test "a step that does not fit in memory is stored in no part" {
    const first, const second = comptime steps(early);

    var roomy: Storage = .{ .memory = .init(testing.allocator, 1 << 20) };
    defer roomy.deinit();

    try roomy.append(first);

    // Room for the first step and not for the second, and then for none.
    const enough = roomy.memory.size;

    var storage: Storage = .{ .memory = .init(testing.allocator, enough) };
    defer storage.deinit();

    try storage.append(first);
    try testing.expectError(error.NotStored, storage.append(second));
    try testing.expectEqual(2, try changes(&storage, early));
    try testing.expectEqual(enough, storage.memory.size);

    storage.memory.capacity = enough + 1;

    try testing.expectError(error.NotStored, storage.append((comptime steps(late))[0]));
    try testing.expectError(error.NotFound, changes(&storage, late));
}

test "a step that a crash cut is gone once its tree is loaded, and the next one follows the last whole" {
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var storage: Storage = .{ .files = try .init(testing.allocator, io, tmp.dir, "data") };
    defer storage.deinit();

    const first, const second = comptime steps(early);
    const path = "data/trees/11111111-1111-1111-1111-111111111111.jsonl";

    try storage.append(first);

    const before = (try tmp.dir.statFile(io, path, .{})).size;

    {
        const file = try tmp.dir.openFile(io, path, .{ .mode = .write_only });
        defer file.close(io);

        try file.writePositionalAll(io, "[{\"tree\":\"1111", before);
    }

    try testing.expectEqual(2, try changes(&storage, early));
    try testing.expectEqual(before, (try tmp.dir.statFile(io, path, .{})).size);

    try storage.append(second);
    try testing.expectEqual(4, try changes(&storage, early));
}

/// The system of a test whose disk fails when the test says.
const Faults = struct {
    /// A write moves its bytes and fails after.
    var write = false;
    /// A file is not cut.
    var cut = false;

    var vtable: std.Io.VTable = undefined;

    fn io() std.Io {
        vtable = testing.io.vtable.*;
        vtable.fileWritePositional = fileWritePositional;
        vtable.fileSetLength = fileSetLength;

        return .{ .userdata = testing.io.userdata, .vtable = &vtable };
    }

    fn fileWritePositional(
        userdata: ?*anyopaque,
        file: std.Io.File,
        header: []const u8,
        data: []const []const u8,
        splat: usize,
        offset: u64,
    ) std.Io.File.WritePositionalError!usize {
        const len = try testing.io.vtable.fileWritePositional(userdata, file, header, data, splat, offset);

        return if (write) error.NoSpaceLeft else len;
    }

    fn fileSetLength(userdata: ?*anyopaque, file: std.Io.File, len: u64) std.Io.File.SetLengthError!void {
        if (cut) return error.InputOutput;

        try testing.io.vtable.fileSetLength(userdata, file, len);
    }
};

test "a refused step that the disk does not give back is never read" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var storage: Storage = .{ .files = try .init(testing.allocator, Faults.io(), tmp.dir, "data") };
    defer storage.deinit();

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const first, const second = comptime steps(early);

    try storage.append(first);

    // The step is refused and gone.
    Faults.write = true;
    defer Faults.write = false;

    try testing.expectError(error.NotStored, storage.append(second));
    try testing.expectEqual(2, try changes(&storage, early));

    // The step is refused, and all of it is in the file.
    Faults.cut = true;
    defer Faults.cut = false;

    try testing.expectError(error.NotStored, storage.append(second));
    try testing.expectError(error.Failed, changes(&storage, early));

    const listed = try storage.list(arena.allocator());

    try testing.expectEqual(0, listed.trees.len);
    try testing.expectEqual(.failed, listed.unreadable[0].code);

    // It leaves the file once the disk is well, before anyone reads it.
    Faults.write = false;
    Faults.cut = false;

    try testing.expectEqual(2, try changes(&storage, early));
    try testing.expectEqual(0, storage.files.unsettled.count());

    try storage.append(second);
    try testing.expectEqual(4, try changes(&storage, early));
}

test "a damaged file keeps the step at its end that was cut" {
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var storage: Storage = .{ .files = try .init(testing.allocator, io, tmp.dir, "data") };
    defer storage.deinit();

    // The tree has no chat, which only the end of the records can tell.
    try storage.append((comptime steps(early))[0][0..1]);

    const trees = storage.files.trees;
    const name = "11111111-1111-1111-1111-111111111111.jsonl";
    const before = (try trees.statFile(io, name, .{})).size;

    {
        const file = try trees.openFile(io, name, .{ .mode = .write_only });
        defer file.close(io);

        try file.writePositionalAll(io, "[{\"tree", before);
    }

    try testing.expectError(error.Damaged, changes(&storage, early));
    try testing.expectEqual(before + 7, (try trees.statFile(io, name, .{})).size);
}

test "a file that cannot be read is told apart from the others and stays as it is" {
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var storage: Storage = .{ .files = try .init(testing.allocator, io, tmp.dir, "data") };
    defer storage.deinit();

    try storage.append((comptime steps(early))[0]);

    const trees = storage.files.trees;
    const damaged = "{\"format\":\"arxile.tree\",\"version\":1}\nnonsense\n[]\n";

    try trees.writeFile(io, .{ .sub_path = "12121212-1212-1212-1212-121212121212.jsonl", .data = damaged });
    try trees.writeFile(io, .{ .sub_path = "13131313-1313-1313-1313-131313131313.jsonl", .data = "{\"format\":\"arxile.tree\",\"version\":2}\n" });

    // The file of one tree under the name of another.
    try trees.copyFile("11111111-1111-1111-1111-111111111111.jsonl", trees, "14141414-1414-1414-1414-141414141414.jsonl", io, .{});

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const listed = try storage.list(arena.allocator());

    try testing.expectEqual(1, listed.trees.len);
    try testing.expectEqual(3, listed.unreadable.len);
    try testing.expectEqual(.damaged, listed.unreadable[0].code);
    try testing.expectEqual(.newer, listed.unreadable[1].code);
    try testing.expectEqual(.damaged, listed.unreadable[2].code);

    try testing.expectError(error.Damaged, changes(&storage, late));
    try testing.expectError(error.Newer, changes(&storage, .{ .bytes = @splat(0x13) }));
    try testing.expectError(error.Damaged, changes(&storage, .{ .bytes = @splat(0x14) }));

    const kept = try trees.readFileAlloc(io, "12121212-1212-1212-1212-121212121212.jsonl", arena.allocator(), .limited(1 << 10));

    try testing.expectEqualStrings(damaged, kept);
}
