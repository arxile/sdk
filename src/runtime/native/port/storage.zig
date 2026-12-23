// SPDX-License-Identifier: MPL-2.0

//! The storage: where the changes of the trees and the versions of the
//! definitions are kept, a log for each. A host chooses one at its start.

const std = @import("std");
const kernel_zig = @import("kernel");
const protocol = @import("protocol");

const definition_zig = @import("storage/definition.zig");
const log_zig = @import("storage/log.zig");
const tree_zig = @import("storage/tree.zig");

pub const Files = @import("storage/files.zig").Files;
pub const Memory = @import("storage/memory.zig").Memory;

pub const AppendError = log_zig.AppendError;
pub const ListError = log_zig.ListError;
pub const ReadError = log_zig.ReadError;
pub const escape_len = log_zig.escape_len;
pub const line_len = log_zig.line_len;

const Allocator = std.mem.Allocator;
const DefinitionId = protocol.id.DefinitionId;
const DefinitionList = Reply.DefinitionList;
const Event = protocol.event.Event;
const Reply = protocol.command.Reply;
const TreeId = protocol.id.TreeId;
const TreeList = Reply.TreeList;
const VersionId = protocol.id.VersionId;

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

        const step: tree_zig.Step = .{ .records = records };

        switch (storage.*) {
            inline else => |*chosen| try chosen.append(.{ .trees = records[0].tree }, step),
        }
    }

    /// Hands the steps of a tree to `restore`, which the caller commits. A
    /// step at the end of the log that was never acknowledged is gone from
    /// it after.
    pub fn load(storage: *Storage, restore: *kernel_zig.Restore) ReadError!void {
        const replay: tree_zig.Replay = .{ .restore = restore };

        switch (storage.*) {
            inline else => |*chosen| try chosen.read(.{ .trees = restore.id }, replay),
        }
    }

    /// The trees the storage holds, for a client to choose from. It takes
    /// the first step of each and lives in `arena`.
    pub fn list(storage: *Storage, arena: Allocator) ListError!TreeList {
        var trees: std.ArrayList(TreeList.Listed) = .empty;
        var unreadable: std.ArrayList(TreeList.Unreadable) = .empty;

        for (try storage.keys(arena, .trees)) |key| {
            const id = key.trees;

            const glance: tree_zig.Glance = .{ .arena = arena, .id = id };

            const looked: ReadError!TreeList.Listed = switch (storage.*) {
                inline else => |*chosen| chosen.glance(key, glance),
            };

            if (looked) |listed| {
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

    /// Stores what one step did to a definition: a version, or a removal.
    pub fn change(storage: *Storage, changed: kernel_zig.Change) AppendError!void {
        switch (changed) {
            .added => |added| {
                const step: definition_zig.Step = .{ .version = added.version };

                switch (storage.*) {
                    inline else => |*chosen| try chosen.append(.{ .definitions = added.definition }, step),
                }
            },
            .removed => |removed| {
                const key: Key = .{ .definitions = removed.definition };

                const version = removed.version orelse return switch (storage.*) {
                    inline else => |*chosen| chosen.remove(key),
                };

                const without: definition_zig.Without = .{ .removed = version };

                switch (storage.*) {
                    inline else => |*chosen| try chosen.rewrite(key, without),
                }
            },
        }
    }

    /// Which versions a definition has, for a change that follows. It lives
    /// in `arena`.
    pub fn index(storage: *Storage, arena: Allocator, id: DefinitionId) ReadError!definition_zig.Index.Found {
        return storage.look(arena, id, .none);
    }

    /// One version of a definition, the latest when none is named, and
    /// which others there are.
    pub fn find(storage: *Storage, arena: Allocator, id: DefinitionId, version: ?VersionId) ReadError!Reply.DefinitionRead {
        const found = try storage.look(arena, id, if (version) |one| .{ .one = one } else .latest);

        return .{ .version = found.version orelse return error.NotFound, .versions = found.labels };
    }

    fn look(
        storage: *Storage,
        arena: Allocator,
        id: DefinitionId,
        wanted: definition_zig.Index.Wanted,
    ) ReadError!definition_zig.Index.Found {
        const reader: definition_zig.Index = .{ .arena = arena, .wanted = wanted };

        return switch (storage.*) {
            inline else => |*chosen| chosen.read(.{ .definitions = id }, reader),
        };
    }

    /// The definitions the storage holds, each by its latest version. It
    /// lives in `arena`.
    pub fn definitions(storage: *Storage, arena: Allocator) ListError!DefinitionList {
        var listed: std.ArrayList(DefinitionList.Listed) = .empty;
        var unreadable: std.ArrayList(DefinitionList.Unreadable) = .empty;

        for (try storage.keys(arena, .definitions)) |key| {
            const id = key.definitions;

            const reader: definition_zig.Index = .{ .arena = arena };

            const looked: ReadError!definition_zig.Index.Found = switch (storage.*) {
                inline else => |*chosen| chosen.glance(key, reader),
            };

            if (looked) |found| {
                try listed.append(arena, .{
                    .definition = id,
                    .kind = found.kind,
                    .latest = found.labels[found.labels.len - 1],
                    .versions = found.labels.len,
                });
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NotFound => {},
                else => |other| try unreadable.append(arena, .{ .definition = id, .code = code(other) }),
            }
        }

        return .{ .definitions = listed.items, .unreadable = unreadable.items };
    }

    /// The logs on one shelf in the order in which they were begun.
    fn keys(storage: *Storage, arena: Allocator, shelf: Shelf) ListError![]Key {
        const found = switch (storage.*) {
            inline else => |*chosen| try chosen.list(arena, shelf),
        };

        std.mem.sortUnstable(Key, found, {}, Key.precedes);

        return found;
    }
};

/// Where a log stands. A storage of files names a directory for each.
pub const Shelf = enum { definitions, trees };

/// Names a log by the id of what it holds.
pub const Key = union(Shelf) {
    definitions: DefinitionId,
    trees: TreeId,

    pub const text_len: usize = TreeId.text_len;

    pub fn toText(key: Key) [text_len]u8 {
        return switch (key) {
            inline else => |id| id.toText(),
        };
    }

    pub fn fromText(shelf: Shelf, text: []const u8) ?Key {
        return switch (shelf) {
            .definitions => .{ .definitions = DefinitionId.fromText(text) catch return null },
            .trees => .{ .trees = TreeId.fromText(text) catch return null },
        };
    }

    /// An id begins with the time it was made at.
    fn precedes(_: void, a: Key, b: Key) bool {
        return std.mem.lessThan(u8, &a.bytes(), &b.bytes());
    }

    fn bytes(key: Key) [16]u8 {
        return switch (key) {
            inline else => |id| id.bytes,
        };
    }
};

/// How a client is told that a log cannot be read.
pub fn code(err: ReadError) protocol.failure.Code {
    return switch (err) {
        error.Damaged => .damaged,
        error.Failed, error.OutOfMemory => .failed,
        error.Newer => .newer,
        error.NotFound => .not_found,
    };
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
    var kernel: kernel_zig.Kernel = .init(testing.allocator, .{});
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

test "a file of an older version stays as it is until a step goes into it" {
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();

    var storage: Storage = .{ .files = try .init(testing.allocator, io, tmp.dir, "data") };
    defer storage.deinit();

    const first, const second = comptime steps(early);
    const path = "data/trees/11111111-1111-1111-1111-111111111111.jsonl";
    const old_line = "{\"format\":\"arxile.tree\",\"version\":1}\n";
    const new_line = comptime tree_zig.Step.log_form.opening();
    const strange_line = "{\"format\":\"arxile.tree\",\"version\":0}\n";

    try storage.append(first);
    try overwrite(tmp.dir, path, old_line);

    const before = try tmp.dir.readFileAlloc(io, path, arena, .unlimited);

    try testing.expectEqual(1, (try storage.list(arena)).trees.len);
    try testing.expectEqual(2, try changes(&storage, early));
    try testing.expectEqualStrings(before, try tmp.dir.readFileAlloc(io, path, arena, .unlimited));

    try storage.append(second);

    const after = try tmp.dir.readFileAlloc(io, path, arena, .unlimited);

    try testing.expectStringStartsWith(after, new_line);
    try testing.expectStringStartsWith(after[new_line.len..], before[old_line.len..]);
    try testing.expectEqual(4, try changes(&storage, early));

    // Whoever wrote such a line, no step goes under it.
    try overwrite(tmp.dir, path, strange_line);

    try testing.expectError(error.NotStored, storage.append(second));
    try testing.expectEqualStrings(strange_line, (try tmp.dir.readFileAlloc(io, path, arena, .unlimited))[0..strange_line.len]);
    try testing.expectEqual(after.len, (try tmp.dir.statFile(io, path, .{})).size);
}

/// Writes `line` over the first bytes of a file.
fn overwrite(dir: std.Io.Dir, path: []const u8, line: []const u8) !void {
    const file = try dir.openFile(testing.io, path, .{ .mode = .write_only });
    defer file.close(testing.io);

    try file.writePositionalAll(testing.io, line, 0);
}

const persona: DefinitionId = .{ .bytes = @splat(0x21) };
const older: VersionId = .{ .bytes = @splat(0x31) };
const newer: VersionId = .{ .bytes = @splat(0x32) };

fn adding(id: VersionId, description: []const u8) kernel_zig.Change {
    return .{ .added = .{ .definition = persona, .version = .{
        .id = id,
        .parent = if (id.eql(older)) null else older,
        .created = 1,
        .name = "Ann",
        .body = .{ .persona = .{ .description = description } },
    } } };
}

fn removing(version: ?VersionId) kernel_zig.Change {
    return .{ .removed = .{ .definition = persona, .version = version } };
}

/// What every storage does alike with a definition.
fn expectDefined(storage: *Storage) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();

    try testing.expectError(error.NotFound, storage.index(arena, persona));
    try testing.expectError(error.NotStored, storage.change(adding(newer, "Taller.")));
    try testing.expectError(error.NotStored, storage.change(removing(older)));

    try storage.change(adding(older, "Tall."));
    try testing.expectError(error.NotStored, storage.change(adding(older, "Tall.")));
    try storage.change(adding(newer, "Taller."));

    const known = try storage.index(arena, persona);

    try testing.expectEqual(.persona, known.kind);
    try testing.expectEqual(2, known.labels.len);

    const latest = try storage.find(arena, persona, null);
    const first = try storage.find(arena, persona, older);

    try testing.expectEqualStrings("Taller.", latest.version.body.persona.description.?);
    try testing.expectEqualStrings("Tall.", first.version.body.persona.description.?);
    try testing.expectEqual(2, first.versions.len);
    try testing.expectError(error.NotFound, storage.find(arena, persona, .{ .bytes = @splat(0x33) }));

    const listed = try storage.definitions(arena);

    try testing.expectEqual(1, listed.definitions.len);
    try testing.expectEqual(newer, listed.definitions[0].latest.id);
    try testing.expectEqual(2, listed.definitions[0].versions);

    // A definition is no tree.
    try testing.expectEqual(0, (try storage.list(arena)).trees.len);

    try storage.change(removing(older));
    try testing.expectError(error.NotFound, storage.find(arena, persona, older));
    try testing.expectEqualStrings("Taller.", (try storage.find(arena, persona, null)).version.body.persona.description.?);

    try storage.change(removing(null));
    try testing.expectError(error.NotFound, storage.find(arena, persona, null));
    try testing.expectEqual(0, (try storage.definitions(arena)).definitions.len);

    // A line may be longer than what its memory keeps for the next.
    const long: [log_zig.retained_len + 1]u8 = @splat('a');

    try storage.change(adding(older, &long));
    try testing.expectEqualStrings(&long, (try storage.find(arena, persona, null)).version.body.persona.description.?);
    try storage.change(removing(null));
}

test "a storage in memory keeps the versions of a definition" {
    var storage: Storage = .{ .memory = .init(testing.allocator, 1 << 22) };
    defer storage.deinit();

    try expectDefined(&storage);
    try testing.expectEqual(0, storage.memory.size);
}

test "a storage of files keeps the versions of a definition, and nothing of a removed one" {
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var storage: Storage = .{ .files = try .init(testing.allocator, io, tmp.dir, "data") };
    defer storage.deinit();

    try expectDefined(&storage);

    const removed = "A secret.";

    try storage.change(adding(older, removed));
    try storage.change(adding(newer, "Taller."));
    try storage.change(removing(older));

    const path = "data/definitions/21212121-2121-2121-2121-212121212121.jsonl";
    const left = try tmp.dir.readFileAlloc(io, path, testing.allocator, .limited(1 << 12));
    defer testing.allocator.free(left);

    try testing.expect(std.mem.find(u8, left, removed) == null);
    try testing.expect(std.mem.find(u8, left, "Taller.") != null);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "data/definitions/" ++ Files.draft, .{}));
}

test "a draft that a crash left does not outlive the definition it holds" {
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = "data/definitions/" ++ Files.draft;

    {
        var storage: Storage = .{ .files = try .init(testing.allocator, io, tmp.dir, "data") };
        defer storage.deinit();

        try storage.change(adding(older, "A secret."));

        // One that could not be removed while the storage lives.
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "A secret." });
        try storage.change(removing(null));
        try testing.expectError(error.FileNotFound, tmp.dir.access(io, path, .{}));

        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "A secret." });
    }

    var storage: Storage = .{ .files = try .init(testing.allocator, io, tmp.dir, "data") };
    defer storage.deinit();

    try testing.expectError(error.FileNotFound, tmp.dir.access(io, path, .{}));
}

test "a version that the disk does not let go stays, and the log is whole" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var storage: Storage = .{ .files = try .init(testing.allocator, Faults.io(), tmp.dir, "data") };
    defer storage.deinit();

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    try storage.change(adding(older, "Tall."));
    try storage.change(adding(newer, "Taller."));

    Faults.write = true;
    defer Faults.write = false;

    try testing.expectError(error.NotStored, storage.change(removing(older)));

    Faults.write = false;

    try testing.expectEqual(2, (try storage.index(arena.allocator(), persona)).labels.len);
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

    const trees = storage.files.dirs.get(.trees);
    const name = "11111111-1111-1111-1111-111111111111.jsonl";
    const cut = "[{\"tree";
    const before = (try trees.statFile(io, name, .{})).size;

    {
        const file = try trees.openFile(io, name, .{ .mode = .write_only });
        defer file.close(io);

        try file.writePositionalAll(io, cut, before);
    }

    try testing.expectError(error.Damaged, changes(&storage, early));
    try testing.expectEqual(before + cut.len, (try trees.statFile(io, name, .{})).size);
}

test "a file that cannot be read is told apart from the others and stays as it is" {
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var storage: Storage = .{ .files = try .init(testing.allocator, io, tmp.dir, "data") };
    defer storage.deinit();

    try storage.append((comptime steps(early))[0]);

    const trees = storage.files.dirs.get(.trees);
    const damaged = "{\"format\":\"arxile.tree\",\"version\":1}\nnonsense\n[]\n";

    try trees.writeFile(io, .{ .sub_path = "12121212-1212-1212-1212-121212121212.jsonl", .data = damaged });
    try trees.writeFile(io, .{ .sub_path = "13131313-1313-1313-1313-131313131313.jsonl", .data = "{\"format\":\"arxile.tree\",\"version\":9}\n" });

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

    // Nor does a definition that cannot be read cost the list the others.
    try storage.change(adding(older, "Tall."));
    try storage.files.dirs.get(.definitions).writeFile(io, .{ .sub_path = "12121212-1212-1212-1212-121212121212.jsonl", .data = damaged });

    const defined = try storage.definitions(arena.allocator());

    try testing.expectEqual(1, defined.definitions.len);
    try testing.expectEqual(1, defined.unreadable.len);
    try testing.expectEqual(.damaged, defined.unreadable[0].code);
}
