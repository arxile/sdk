// SPDX-License-Identifier: MPL-2.0

//! A storage that keeps each log in a file of its own. A change is stored
//! once the disk holds it. The files are open to their owner alone and
//! are not encrypted.
//!
//! A cancelation waits until an operation here has ended. One in the
//! middle would leave a file half changed, and the next wait of the host
//! hears of it as well.

const std = @import("std");
const builtin = @import("builtin");

const log_zig = @import("log.zig");
const storage_zig = @import("../storage.zig");

const Allocator = std.mem.Allocator;
const AppendError = log_zig.AppendError;
const Io = std.Io;
const Key = storage_zig.Key;
const ReadError = log_zig.ReadError;
const Shelf = storage_zig.Shelf;

const private_file: Io.File.Permissions = if (Io.File.Permissions.has_executable_bit) .fromMode(0o600) else .default_file;
const private_dir: Io.File.Permissions = if (Io.File.Permissions.has_executable_bit) .fromMode(0o700) else .default_dir;

const extension: []const u8 = ".jsonl";

/// The bytes that a read or a write of a file moves at once.
const buffer_len: usize = 64 << 10;

const FileName = [Key.text_len + extension.len]u8;

fn fileName(key: Key) FileName {
    return key.toText() ++ extension.*;
}

pub const Files = struct {
    gpa: Allocator,
    io: Io,
    /// The directory of each shelf, named for it, which holds a file for
    /// each log.
    dirs: std.enums.EnumArray(Shelf, Io.Dir),
    /// Locked for as long as the storage lives. A second process would add
    /// to logs that this one relies on.
    lock: Io.File,
    /// The logs whose files may hold a step that was refused, because the
    /// disk took neither the step nor its removal, and how long each file
    /// was before it. Such a file is cut before it is read.
    unsettled: std.array_hash_map.Auto(Key, u64) = .empty,

    /// Where a log is written before the file has its name. A crash may
    /// leave one behind, and the next log removes it.
    pub const draft: []const u8 = "draft";

    pub const InitError = error{
        /// Another process holds the directory.
        InUse,
    } || Io.Dir.CreateDirError || Io.Dir.DeleteFileError || Io.Dir.OpenError || Io.File.OpenError || Io.File.SyncError;

    /// Keeps the logs under `path` in `parent`, and makes the directories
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

        var dirs: std.enums.EnumArray(Shelf, Io.Dir) = .initUndefined();
        var opened: usize = 0;

        const shelves = std.enums.values(Shelf);
        errdefer for (shelves[0..opened]) |shelf| dirs.get(shelf).close(io);

        for (shelves) |shelf| {
            dirs.set(shelf, try openMade(io, root, @tagName(shelf)));
            opened += 1;

            // A run before this one may have ended between a name it gave
            // and the word of the disk that it holds the name. A draft it
            // left could outlive a log that is removed.
            try dropFile(io, dirs.get(shelf), draft);
            try settleDir(io, dirs.get(shelf));
        }

        try settleDir(io, root);

        return .{ .gpa = gpa, .io = io, .dirs = dirs, .lock = lock };
    }

    pub fn deinit(files: *Files) void {
        files.unsettled.deinit(files.gpa);

        for (files.dirs.values) |dir| dir.close(files.io);

        files.lock.close(files.io);
    }

    pub fn append(files: *Files, key: Key, step: anytype) AppendError!void {
        const io = files.io;
        const name = fileName(key);

        const held = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(held);

        // A step that cannot be taken back is remembered, which must not
        // fail then.
        files.unsettled.ensureUnusedCapacity(files.gpa, 1) catch return error.NotStored;

        if (step.opens()) return files.create(key, step);

        const file = files.dirs.get(key).openFile(io, &name, .{ .mode = .read_write }) catch return error.NotStored;
        defer file.close(io);

        const before = file.length(io) catch return error.NotStored;

        files.renew(file, @TypeOf(step).log_form) catch return error.NotStored;

        files.write(file, before, step) catch {
            // Part of the step may be in the file, and all of it when the
            // disk did not confirm it.
            files.cut(file, before) catch files.unsettled.putAssumeCapacity(key, before);

            return error.NotStored;
        };
    }

    /// Gives a file that an older core began the first line of this one, and
    /// returns once the disk holds it, so that no step stands under an
    /// opening that an older core would read. When the step is refused after
    /// that, the new line over old steps is as good.
    fn renew(files: *Files, file: Io.File, comptime form: log_zig.Form) !void {
        const opening = comptime form.opening();

        var held: [opening.len]u8 = undefined;

        const line = held[0..try file.readPositionalAll(files.io, &held, 0)];

        if (std.mem.eql(u8, line, opening)) return;

        for (comptime form.openings()) |older| {
            if (std.mem.eql(u8, line, older)) break;
        } else return error.UnknownForm;

        try file.writePositionalAll(files.io, opening, 0);
        try settle(files.io, file);
    }

    /// Makes the file of a log with its first step. The file gets its name
    /// once the step is whole, and never takes that of another.
    fn create(files: *Files, key: Key, step: anytype) AppendError!void {
        const dir = files.dirs.get(key);
        const name = fileName(key);

        {
            // The next log removes a draft that stays.
            errdefer dir.deleteFile(files.io, draft) catch {};

            files.sketch(dir, step) catch return error.NotStored;
            dir.renamePreserve(draft, dir, &name, files.io) catch return error.NotStored;
        }

        settleDir(files.io, dir) catch {
            files.erase(key) catch files.unsettled.putAssumeCapacity(key, 0);

            return error.NotStored;
        };
    }

    /// Writes the first step of a log apart from the logs.
    fn sketch(files: *Files, dir: Io.Dir, step: anytype) !void {
        const file = try files.openDraft(dir);
        defer file.close(files.io);

        try files.write(file, 0, step);
    }

    fn openDraft(files: *Files, dir: Io.Dir) !Io.File {
        // The draft that a crash left may be the file of a log as well,
        // where the system names a file anew by a second link to it. It is
        // therefore removed and not written over.
        try dropFile(files.io, dir, draft);

        return dir.createFile(files.io, draft, .{ .exclusive = true, .permissions = private_file });
    }

    /// Writes one step from `at` on, and returns once the disk holds it.
    fn write(files: *Files, file: Io.File, at: u64, step: anytype) !void {
        var buffer: [buffer_len]u8 = undefined;
        var writer = file.writer(files.io, &buffer);

        writer.pos = at;

        try step.write(&writer.interface);
        try writer.interface.flush();

        if (writer.pos - at > log_zig.line_len) return error.StepTooLong;

        try settle(files.io, file);
    }

    fn cut(files: *Files, file: Io.File, len: u64) !void {
        try file.setLength(files.io, len);
        try settle(files.io, file);
    }

    fn erase(files: *Files, key: Key) !void {
        const dir = files.dirs.get(key);

        try dropFile(files.io, dir, &fileName(key));
        try settleDir(files.io, dir);
    }

    /// Takes out of a file a step that was refused.
    fn takeBack(files: *Files, key: Key) !void {
        const before = files.unsettled.get(key) orelse return;

        if (before == 0) {
            try files.erase(key);
        } else {
            const file = try files.dirs.get(key).openFile(files.io, &fileName(key), .{ .mode = .write_only });
            defer file.close(files.io);

            try files.cut(file, before);
        }

        _ = files.unsettled.swapRemove(key);
    }

    /// Hands a log to `reader`, whose steps the caller goes on from. What
    /// stands behind the whole ones is gone from the file after.
    pub fn read(files: *Files, key: Key, reader: anytype) ReadError!@TypeOf(reader).Found {
        const io = files.io;

        const held = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(held);

        const file = try files.open(key, .read_write);
        defer file.close(io);

        const found, const whole = try files.hand(file, reader);
        const length = file.length(io) catch return error.Failed;

        // The next step is written where the last whole one ends. The last
        // whole one may be of a run that ended before the disk confirmed
        // it, and nobody hears of it before the disk does.
        if (length != whole) file.setLength(io, whole) catch return error.Failed;

        settle(io, file) catch return error.Failed;

        return found;
    }

    /// Hands a log to `reader` for a look and leaves the file as it is.
    pub fn glance(files: *Files, key: Key, reader: anytype) ReadError!@TypeOf(reader).Found {
        const held = files.io.swapCancelProtection(.blocked);
        defer _ = files.io.swapCancelProtection(held);

        const file = try files.open(key, .read_only);
        defer file.close(files.io);

        const found, _ = try files.hand(file, reader);

        return found;
    }

    fn open(files: *Files, key: Key, mode: Io.Dir.OpenFileOptions.Mode) ReadError!Io.File {
        files.takeBack(key) catch return error.Failed;

        return files.dirs.get(key).openFile(files.io, &fileName(key), .{ .mode = mode }) catch |err| switch (err) {
            error.FileNotFound => error.NotFound,
            else => error.Failed,
        };
    }

    /// Returns what `reader` found, and how many bytes hold whole steps.
    fn hand(files: *Files, file: Io.File, reader: anytype) ReadError!struct { @TypeOf(reader).Found, u64 } {
        var buffer: [buffer_len]u8 = undefined;
        var source = file.reader(files.io, &buffer);

        var lines: log_zig.Lines = .init(files.gpa, &source.interface);
        defer lines.deinit();

        return .{ try reader.read(&lines), lines.whole };
    }

    /// Puts in the place of a log what `editor` makes of it. The file is
    /// the old one or the new one, whole.
    pub fn rewrite(files: *Files, key: Key, editor: anytype) AppendError!void {
        const io = files.io;
        const dir = files.dirs.get(key);

        const held = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(held);

        {
            errdefer dir.deleteFile(io, draft) catch {};

            files.redraft(key, editor) catch return error.NotStored;
            dir.rename(draft, dir, &fileName(key), io) catch return error.NotStored;
        }

        // The new log is the one that is read from here on. Only a loss of
        // power could bring the old one back when the disk does not
        // confirm the name, and a refusal would deny what happened.
        settleDir(io, dir) catch {};
    }

    fn redraft(files: *Files, key: Key, editor: anytype) !void {
        const io = files.io;

        const old = try files.open(key, .read_only);
        defer old.close(io);

        const new = try files.openDraft(files.dirs.get(key));
        defer new.close(io);

        var from: [buffer_len]u8 = undefined;
        var into: [buffer_len]u8 = undefined;
        var source = old.reader(io, &from);
        var writer = new.writer(io, &into);

        var lines: log_zig.Lines = .init(files.gpa, &source.interface);
        defer lines.deinit();

        try editor.copy(files.gpa, &lines, &writer.interface);
        try writer.interface.flush();
        try settle(io, new);
    }

    pub fn remove(files: *Files, key: Key) AppendError!void {
        const io = files.io;
        const dir = files.dirs.get(key);

        const held = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(held);

        // A draft that could not be removed may hold what the log did.
        dropFile(io, dir, draft) catch return error.NotStored;
        dropFile(io, dir, &fileName(key)) catch return error.NotStored;

        _ = files.unsettled.swapRemove(key);

        // As in `rewrite`, the log is gone whatever the disk says of it.
        settleDir(io, dir) catch {};
    }

    /// The logs that have a file on one shelf, in no order. A file with
    /// another name than this storage gives is none of its own.
    pub fn list(files: *Files, arena: Allocator, shelf: Shelf) log_zig.ListError![]Key {
        const io = files.io;

        const held = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(held);

        var found: std.ArrayList(Key) = .empty;
        var entries = files.dirs.get(shelf).iterate();

        while (entries.next(io) catch return error.Failed) |entry| {
            const text = std.mem.cutSuffix(u8, entry.name, extension) orelse continue;
            const key = Key.fromText(shelf, text) orelse continue;

            if (std.mem.eql(u8, &fileName(key), entry.name)) try found.append(arena, key);
        }

        return found.items;
    }
};

/// Removes a file. One that is not there is passed over.
fn dropFile(io: Io, dir: Io.Dir, name: []const u8) Io.Dir.DeleteFileError!void {
    dir.deleteFile(io, name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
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
    if (builtin.target.os.tag == .windows) return;

    return settle(io, .{ .handle = dir.handle, .flags = .{ .nonblocking = false } });
}

/// Returns once the disk holds what was written. On a Mac `fsync` leaves
/// it in the cache of the drive, which a loss of power empties, and a call
/// of its own empties it onto the disk. A file system may lack that call,
/// and then `fsync` is all it has.
fn settle(io: Io, file: Io.File) Io.File.SyncError!void {
    if (builtin.target.os.tag.isDarwin()) {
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

const early: Key = .{ .trees = .{ .bytes = @splat(0x11) } };
const late: Key = .{ .trees = .{ .bytes = @splat(0x12) } };

/// The first step of a log. A storage of files does not read what it is
/// given.
const Opens = struct {
    text: []const u8,

    const log_form: log_zig.Form = .{ .format = "a log", .version = 1 };

    fn opens(step: Opens) bool {
        _ = step;

        return true;
    }

    fn write(step: Opens, writer: *Io.Writer) Io.Writer.Error!void {
        try writer.writeAll(step.text);
    }
};

test "the files are open to their owner alone, and one storage holds them at a time" {
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var files: Files = try .init(testing.allocator, io, tmp.dir, "home/data");
    defer files.deinit();

    try testing.expectError(error.InUse, Files.init(testing.allocator, io, tmp.dir, "home/data"));
    try files.append(early, Opens{ .text = "one\n" });

    if (!Io.File.Permissions.has_executable_bit) return;

    const modes = [_]struct { []const u8, std.posix.mode_t }{
        .{ "home", 0o700 },
        .{ "home/data", 0o700 },
        .{ "home/data/lock", 0o600 },
        .{ "home/data/definitions", 0o700 },
        .{ "home/data/trees", 0o700 },
        .{ "home/data/trees/" ++ comptime fileName(early), 0o600 },
    };

    for (modes) |expected| {
        const path, const mode = expected;
        const stat = try tmp.dir.statFile(io, path, .{});

        try testing.expectEqual(mode, stat.permissions.toMode() & 0o777);
    }

    // Nothing of the way there is left.
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "home/data/trees/" ++ Files.draft, .{}));
}

test "a file with a name of another kind is no log, and a shelf lists its own" {
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var files: Files = try .init(testing.allocator, io, tmp.dir, "data");
    defer files.deinit();

    const key: Key = .{ .trees = .{ .bytes = @splat(0xab) } };
    const names = [_][]const u8{ Files.draft, "notes.jsonl", ".DS_Store", comptime &fileName(key), "CDCDCDCD-CDCD-CDCD-CDCD-CDCDCDCDCDCD.jsonl" };

    for (names) |name| try files.dirs.get(.trees).writeFile(io, .{ .sub_path = name, .data = "" });

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    try testing.expectEqualSlices(Key, &.{key}, try files.list(arena.allocator(), .trees));
    try testing.expectEqual(0, (try files.list(arena.allocator(), .definitions)).len);
}

test "a draft that a crash left as a second name of a log does not cost the log" {
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var files: Files = try .init(testing.allocator, io, tmp.dir, "data");
    defer files.deinit();

    const dir = files.dirs.get(.trees);
    const name = comptime fileName(early);

    try files.append(early, Opens{ .text = "one\n" });

    const before = try dir.statFile(io, &name, .{});

    try dir.hardLink(&name, dir, Files.draft, io, .{});
    try files.append(late, Opens{ .text = "two\n" });

    const after = try dir.statFile(io, &name, .{});

    try testing.expectEqual(before.inode, after.inode);

    const kept = try dir.readFileAlloc(io, &name, testing.allocator, .limited(1 << 10));
    defer testing.allocator.free(kept);

    try testing.expectEqualStrings("one\n", kept);
}

test "a log that was refused and could not be removed is gone once it is asked for" {
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var files: Files = try .init(testing.allocator, io, tmp.dir, "data");
    defer files.deinit();

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const Look = struct {
        const Found = void;

        fn read(look: @This(), lines: *log_zig.Lines) ReadError!Found {
            _ = look;
            _ = lines;
        }
    };

    try files.append(early, Opens{ .text = "one\n" });
    try files.unsettled.put(testing.allocator, early, 0);

    try testing.expectError(error.NotFound, files.glance(early, Look{}));
    try testing.expectEqual(0, files.unsettled.count());
    try testing.expectEqual(0, (try files.list(arena.allocator(), .trees)).len);
}
