// SPDX-License-Identifier: MPL-2.0

//! A storage that keeps each log in a file of its own. A change is stored
//! once the disk holds it. The files are open to their owner alone and
//! are not encrypted.
//!
//! A cancelation waits until an operation here has ended. One in the
//! middle would leave a file half changed, and the next wait of the host
//! hears of it as well.

const builtin = @import("builtin");
const std = @import("std");
const kernel_zig = @import("kernel");
const protocol = @import("protocol");

const log_zig = @import("log.zig");

const Allocator = std.mem.Allocator;
const AppendError = log_zig.AppendError;
const Event = protocol.event.Event;
const Io = std.Io;
const ReadError = log_zig.ReadError;
const TreeId = protocol.id.TreeId;

const private_file: Io.File.Permissions = if (Io.File.Permissions.has_executable_bit) .fromMode(0o600) else .default_file;
const private_dir: Io.File.Permissions = if (Io.File.Permissions.has_executable_bit) .fromMode(0o700) else .default_dir;

const extension: []const u8 = ".jsonl";

/// Where the first step of a tree is written before the tree has its
/// name. A crash may leave one behind, and the next tree removes it.
const draft: []const u8 = "draft";

/// The bytes that a read or a write of a file moves at once.
const buffer_len: usize = 64 << 10;

const FileName = [TreeId.text_len + extension.len]u8;

fn fileName(tree: TreeId) FileName {
    return tree.toText() ++ extension[0..extension.len].*;
}

pub const Files = struct {
    gpa: Allocator,
    io: Io,
    /// Holds a file for each tree.
    trees: Io.Dir,
    /// Locked for as long as the storage lives. A second process would add
    /// to trees that this one holds in memory.
    lock: Io.File,
    /// The trees whose files may hold a step that was refused, because the
    /// disk took neither the step nor its removal, and how long each file
    /// was before it. Such a file is cut before it is read.
    unsettled: std.array_hash_map.Auto(TreeId, u64) = .empty,

    pub const InitError = error{
        /// Another process holds the directory.
        InUse,
    } || Io.Dir.OpenError || Io.Dir.CreateDirError || Io.File.OpenError || Io.File.SyncError;

    /// Keeps the trees under `path` in `parent`, and makes the directories
    /// that are missing.
    pub fn init(gpa: Allocator, io: Io, parent: Io.Dir, path: []const u8) InitError!Files {
        const root = try openMade(io, parent, path);
        defer root.close(io);

        const lock = root.createFile(io, "lock", .{
            .truncate = false,
            .lock = .exclusive,
            .lock_nonblocking = true,
            .permissions = private_file,
        }) catch |err| switch (err) {
            error.WouldBlock => return error.InUse,
            else => |other| return other,
        };
        errdefer lock.close(io);

        const trees = try openMade(io, root, "trees");
        errdefer trees.close(io);

        // A run before this one may have ended between a name it gave and
        // the word of the disk that it holds the name.
        try settleDir(io, trees);
        try settleDir(io, root);

        return .{ .gpa = gpa, .io = io, .trees = trees, .lock = lock };
    }

    pub fn deinit(files: *Files) void {
        files.unsettled.deinit(files.gpa);
        files.trees.close(files.io);
        files.lock.close(files.io);
    }

    pub fn append(files: *Files, records: []const Event) AppendError!void {
        const io = files.io;
        const tree = records[0].tree;
        const name = fileName(tree);

        const held = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(held);

        // A step that cannot be taken back is remembered, which must not
        // fail then.
        files.unsettled.ensureUnusedCapacity(files.gpa, 1) catch return error.NotStored;

        if (records[0].seq == 1) return files.create(records);

        const file = files.trees.openFile(io, &name, .{ .mode = .write_only }) catch return error.NotStored;
        defer file.close(io);

        const before = file.length(io) catch return error.NotStored;

        files.write(file, before, records) catch {
            // Part of the step may be in the file, and all of it when the
            // disk did not confirm it.
            files.cut(file, before) catch files.unsettled.putAssumeCapacity(tree, before);

            return error.NotStored;
        };
    }

    /// Makes the file of a tree with its first step. The file gets its name
    /// once the step is whole, and never takes that of another.
    fn create(files: *Files, records: []const Event) AppendError!void {
        const tree = records[0].tree;
        const name = fileName(tree);

        {
            // The next tree removes a draft that stays.
            errdefer files.trees.deleteFile(files.io, draft) catch {};

            files.sketch(records) catch return error.NotStored;
            files.trees.renamePreserve(draft, files.trees, &name, files.io) catch return error.NotStored;
        }

        settleDir(files.io, files.trees) catch {
            files.remove(&name) catch files.unsettled.putAssumeCapacity(tree, 0);

            return error.NotStored;
        };
    }

    /// Writes the first step of a tree apart from the trees.
    fn sketch(files: *Files, records: []const Event) !void {
        // The draft that a crash left may be the file of a tree as well,
        // where the system names a file anew by a second link to it. It is
        // therefore removed and not written over.
        files.trees.deleteFile(files.io, draft) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };

        const file = try files.trees.createFile(files.io, draft, .{ .exclusive = true, .permissions = private_file });
        defer file.close(files.io);

        try files.write(file, 0, records);
    }

    /// Writes the records of one step from `at` on, and returns once the
    /// disk holds them.
    fn write(files: *Files, file: Io.File, at: u64, records: []const Event) !void {
        var buffer: [buffer_len]u8 = undefined;
        var writer = file.writer(files.io, &buffer);

        writer.pos = at;

        try log_zig.write(&writer.interface, records);
        try writer.interface.flush();

        if (writer.pos - at > log_zig.line_len) return error.StepTooLong;

        try settle(files.io, file);
    }

    fn cut(files: *Files, file: Io.File, len: u64) !void {
        try file.setLength(files.io, len);
        try settle(files.io, file);
    }

    fn remove(files: *Files, name: *const FileName) !void {
        files.trees.deleteFile(files.io, name) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };

        try settleDir(files.io, files.trees);
    }

    /// Takes out of the file of `tree` a step that was refused.
    fn takeBack(files: *Files, tree: TreeId) !void {
        const before = files.unsettled.get(tree) orelse return;
        const name = fileName(tree);

        if (before == 0) {
            try files.remove(&name);
        } else {
            const file = try files.trees.openFile(files.io, &name, .{ .mode = .write_only });
            defer file.close(files.io);

            try files.cut(file, before);
        }

        _ = files.unsettled.swapRemove(tree);
    }

    pub fn load(files: *Files, restore: *kernel_zig.Restore) ReadError!void {
        const io = files.io;
        const name = fileName(restore.id);

        const held = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(held);

        files.takeBack(restore.id) catch return error.Failed;

        const file = files.trees.openFile(io, &name, .{ .mode = .read_write }) catch |err| return unopened(err);
        defer file.close(io);

        var buffer: [buffer_len]u8 = undefined;
        var reader = file.reader(io, &buffer);

        const whole = try log_zig.replay(files.gpa, &reader.interface, restore);
        const length = file.length(io) catch return error.Failed;

        // The next step is written where the last whole one ends. The last
        // whole one may be of a run that ended before the disk confirmed
        // it, and nobody hears of it before the disk does.
        if (length != whole) file.setLength(io, whole) catch return error.Failed;

        settle(io, file) catch return error.Failed;
    }

    pub fn first(files: *Files, arena: Allocator, tree: TreeId) ReadError![]const Event {
        const io = files.io;
        const name = fileName(tree);

        const held = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(held);

        files.takeBack(tree) catch return error.Failed;

        const file = files.trees.openFile(io, &name, .{}) catch |err| return unopened(err);
        defer file.close(io);

        var buffer: [buffer_len]u8 = undefined;
        var reader = file.reader(io, &buffer);

        return log_zig.first(files.gpa, arena, &reader.interface);
    }

    /// The trees that have a file, in no order. A file with another name
    /// than this storage gives is none of its own.
    pub fn list(files: *Files, arena: Allocator) ReadError![]TreeId {
        const io = files.io;

        const held = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(held);

        var found: std.ArrayList(TreeId) = .empty;
        var entries = files.trees.iterate();

        while (entries.next(io) catch return error.Failed) |entry| {
            const text = std.mem.cutSuffix(u8, entry.name, extension) orelse continue;
            const tree = TreeId.fromText(text) catch continue;

            if (std.mem.eql(u8, &fileName(tree), entry.name)) try found.append(arena, tree);
        }

        return found.items;
    }
};

fn unopened(err: Io.File.OpenError) ReadError {
    return if (err == error.FileNotFound) error.NotFound else error.Failed;
}

/// Opens the directory at `path`, and makes those missing on the way. A
/// directory is an entry of the one above it, so the disk confirms each
/// there.
fn openMade(io: Io, parent: Io.Dir, path: []const u8) Files.InitError!Io.Dir {
    const here = ".";

    return parent.openDir(io, path, .{ .iterate = true }) catch |err| {
        if (err != error.FileNotFound or std.mem.eql(u8, path, here)) return err;

        const above = try openMade(io, parent, Io.Dir.path.dirname(path) orelse here);
        defer above.close(io);

        above.createDir(io, Io.Dir.path.basename(path), private_dir) catch |failure| switch (failure) {
            error.PathAlreadyExists => {},
            else => |other| return other,
        };

        try settleDir(io, above);

        return parent.openDir(io, path, .{ .iterate = true });
    };
}

/// Returns once the disk holds the names in a directory. Windows has no
/// call for it, and its file system keeps a journal of them.
fn settleDir(io: Io, dir: Io.Dir) Io.File.SyncError!void {
    if (builtin.os.tag == .windows) return;

    return settle(io, .{ .handle = dir.handle, .flags = .{ .nonblocking = false } });
}

/// Returns once the disk holds what was written. On a Mac `fsync` leaves
/// it in the cache of the drive, which a loss of power empties, and a call
/// of its own empties it onto the disk. A file system may lack that call,
/// and then `fsync` is all it has.
fn settle(io: Io, file: Io.File) Io.File.SyncError!void {
    if (comptime builtin.os.tag.isDarwin()) {
        while (true) switch (std.posix.errno(std.c.fcntl(file.handle, std.c.F.FULLFSYNC, @as(c_int, 0)))) {
            .SUCCESS => return,
            .INTR => continue,
            .INVAL, .NOTTY, .OPNOTSUPP => break,
            else => return error.InputOutput,
        };
    }

    return file.sync(io);
}

const testing = std.testing;

const early: TreeId = .{ .bytes = @splat(0x11) };

/// A record that opens the file of a tree. A storage does not read what it
/// is given.
fn opens(tree: TreeId) [1]Event {
    return .{.{ .tree = tree, .seq = 1, .body = .{ .@"chat.moved" = .{
        .chat = .{ .bytes = @splat(0x22) },
        .head = .{ .bytes = @splat(0x33) },
    } } }};
}

test "the files are open to their owner alone, and one storage holds them at a time" {
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var files: Files = try .init(testing.allocator, io, tmp.dir, "home/data");
    defer files.deinit();

    try testing.expectError(error.InUse, Files.init(testing.allocator, io, tmp.dir, "home/data"));
    try files.append(&opens(early));

    if (!Io.File.Permissions.has_executable_bit) return;

    const modes = [_]struct { []const u8, std.posix.mode_t }{
        .{ "home", 0o700 },
        .{ "home/data", 0o700 },
        .{ "home/data/lock", 0o600 },
        .{ "home/data/trees", 0o700 },
        .{ "home/data/trees/" ++ comptime fileName(early), 0o600 },
    };

    for (modes) |expected| {
        const path, const mode = expected;
        const stat = try tmp.dir.statFile(io, path, .{});

        try testing.expectEqual(mode, stat.permissions.toMode() & 0o777);
    }

    // Nothing of the way there is left.
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "home/data/trees/" ++ draft, .{}));
}

test "a file with a name of another kind is no tree" {
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var files: Files = try .init(testing.allocator, io, tmp.dir, "data");
    defer files.deinit();

    const tree: TreeId = .{ .bytes = @splat(0xab) };
    const names = [_][]const u8{ "draft", "notes.jsonl", ".DS_Store", comptime &fileName(tree), "CDCDCDCD-CDCD-CDCD-CDCD-CDCDCDCDCDCD.jsonl" };

    for (names) |name| try files.trees.writeFile(io, .{ .sub_path = name, .data = "" });

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    try testing.expectEqualSlices(TreeId, &.{tree}, try files.list(arena.allocator()));
}

test "a draft that a crash left as a second name of a tree does not cost the tree" {
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var files: Files = try .init(testing.allocator, io, tmp.dir, "data");
    defer files.deinit();

    const name = comptime fileName(early);

    try files.append(&opens(early));

    const before = try files.trees.statFile(io, &name, .{});

    try files.trees.hardLink(&name, files.trees, draft, io, .{});
    try files.append(&opens(.{ .bytes = @splat(0x12) }));

    const after = try files.trees.statFile(io, &name, .{});

    try testing.expectEqual(before.inode, after.inode);
    try testing.expectEqual(before.size, after.size);

    const kept = try files.trees.readFileAlloc(io, &name, testing.allocator, .limited(1 << 10));
    defer testing.allocator.free(kept);

    try testing.expect(std.mem.find(u8, kept, "11111111-1111") != null);
}

test "a tree that was refused and could not be removed is gone once it is asked for" {
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var files: Files = try .init(testing.allocator, io, tmp.dir, "data");
    defer files.deinit();

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    try files.append(&opens(early));
    try files.unsettled.put(testing.allocator, early, 0);

    try testing.expectError(error.NotFound, files.first(arena.allocator(), early));
    try testing.expectEqual(0, files.unsettled.count());
    try testing.expectEqual(0, (try files.list(arena.allocator())).len);
}
