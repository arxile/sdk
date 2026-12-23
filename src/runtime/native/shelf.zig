// SPDX-License-Identifier: MPL-2.0

//! What the versions of definitions hold, kept from one command to the next
//! once it was read. A version does not change, so what lies here is never
//! stale; it goes with the version, or to make room.

const std = @import("std");
const kernel_zig = @import("kernel");
const protocol = @import("protocol");

const storage_zig = @import("port/storage.zig");

const Allocator = std.mem.Allocator;
const DefinitionId = protocol.id.DefinitionId;
const Found = kernel_zig.Input.Read.Found;
const Reference = protocol.model.Reference;
const VersionId = protocol.id.VersionId;

pub const Shelf = struct {
    gpa: Allocator,
    /// The bytes that may stay for the next command, and that one command
    /// may need at once. A body is let in before it is measured, so while
    /// one is read the shelf may hold that much more.
    capacity: usize,
    /// What the bodies take together.
    size: usize = 0,
    /// From the one that was not asked for the longest.
    bodies: std.array_hash_map.Auto(Reference, Kept) = .empty,

    const Kept = struct {
        /// Holds the body, and nothing moves it.
        arena: std.heap.ArenaAllocator.State,
        body: *const protocol.definition.Body,
        size: usize,
    };

    pub fn init(gpa: Allocator, capacity: usize) Shelf {
        return .{ .gpa = gpa, .capacity = capacity };
    }

    pub fn deinit(shelf: *Shelf) void {
        for (shelf.bodies.values()) |kept| shelf.free(kept);

        shelf.bodies.deinit(shelf.gpa);
    }

    /// Finds what the versions hold, here or in the storage, and why where
    /// it cannot be had. `references` names each once. The bodies stay
    /// until the next call, and the list lives in `arena`.
    pub fn read(
        shelf: *Shelf,
        arena: Allocator,
        storage: *storage_zig.Storage,
        references: []const Reference,
    ) Allocator.Error![]const kernel_zig.Input.Read {
        const list = try arena.alloc(kernel_zig.Input.Read, references.len);

        var needed: usize = 0;

        for (references, list) |reference, *one| {
            one.* = .{ .reference = reference, .found = try shelf.find(storage, reference) };

            // The ones at the end are those that this command needs.
            if (one.found == .body) needed += 1;

            shelf.shrink(needed);

            if (shelf.size > shelf.capacity) break;
        } else return list;

        // The command needs more than may lie here at once, and the rest is
        // not read for it.
        shelf.shrink(0);

        for (references, list) |reference, *one| one.* = .{ .reference = reference, .found = .{ .lost = .full } };

        return list;
    }

    fn find(shelf: *Shelf, storage: *storage_zig.Storage, reference: Reference) Allocator.Error!Found {
        try shelf.bodies.ensureUnusedCapacity(shelf.gpa, 1);

        if (shelf.bodies.fetchOrderedRemove(reference)) |known| {
            shelf.bodies.putAssumeCapacityNoClobber(known.key, known.value);

            return .{ .body = known.value.body };
        }

        var arena: std.heap.ArenaAllocator = .init(shelf.gpa);
        errdefer arena.deinit();

        const body = try arena.allocator().create(protocol.definition.Body);

        const stored = storage.find(arena.allocator(), reference.definition, reference.version) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |lost| {
                arena.deinit();

                return .{ .lost = storage_zig.code(lost) };
            },
        };

        body.* = stored.version.body;

        const size = arena.queryCapacity();

        shelf.bodies.putAssumeCapacityNoClobber(reference, .{ .arena = arena.state, .body = body, .size = size });

        shelf.size += size;

        return .{ .body = body };
    }

    /// Lets bodies go until the rest fits or only the last `needed` stay.
    fn shrink(shelf: *Shelf, needed: usize) void {
        while (shelf.size > shelf.capacity and shelf.bodies.count() > needed) shelf.remove(0);
    }

    /// Forgets a version that was removed, or all of its definition.
    pub fn drop(shelf: *Shelf, definition: DefinitionId, version: ?VersionId) void {
        var at = shelf.bodies.count();

        while (at != 0) {
            at -= 1;

            const kept = shelf.bodies.keys()[at];
            const gone = kept.definition.eql(definition) and if (version) |one| kept.version.eql(one) else true;

            if (gone) shelf.remove(at);
        }
    }

    fn remove(shelf: *Shelf, at: usize) void {
        const kept = shelf.bodies.values()[at];

        shelf.bodies.orderedRemoveAt(at);
        shelf.size -= kept.size;
        shelf.free(kept);
    }

    fn free(shelf: *Shelf, kept: Kept) void {
        var arena = kept.arena.promote(shelf.gpa);

        arena.deinit();
    }
};

const testing = std.testing;

const said: [1 << 12]u8 = @splat('a');

/// A storage of three personas, each of which says as much as another.
const Bench = struct {
    arena: std.heap.ArenaAllocator,
    storage: storage_zig.Storage,
    shelf: Shelf,

    const references = [_]Reference{ named(1), named(2), named(3) };

    fn init(capacity: usize) !Bench {
        var bench: Bench = .{
            .arena = .init(testing.allocator),
            .storage = .{ .memory = .init(testing.allocator, 1 << 20) },
            .shelf = .init(testing.allocator, capacity),
        };
        errdefer bench.deinit();

        for (references) |reference| try bench.storage.change(.{ .added = .{ .definition = reference.definition, .version = .{
            .id = reference.version,
            .parent = null,
            .created = 1,
            .name = "Ann",
            .body = .{ .persona = .{ .description = &said } },
        } } });

        return bench;
    }

    fn deinit(bench: *Bench) void {
        bench.shelf.deinit();
        bench.storage.deinit();
        bench.arena.deinit();
    }

    fn read(bench: *Bench, wanted: []const Reference) ![]const kernel_zig.Input.Read {
        return bench.shelf.read(bench.arena.allocator(), &bench.storage, wanted);
    }

    fn named(comptime byte: u8) Reference {
        return .{ .definition = .{ .bytes = @splat(byte) }, .version = .{ .bytes = @splat(0x10 + byte) } };
    }
};

/// What one of the personas takes.
fn sizeOfOne() !usize {
    var bench: Bench = try .init(std.math.maxInt(usize));
    defer bench.deinit();

    _ = try bench.read(Bench.references[0..1]);

    return bench.shelf.size;
}

test "a body is read once, and the one that was not asked for the longest makes room" {
    const one, const two, const three = .{ Bench.references[0..1], Bench.references[1..2], Bench.references[2..3] };

    var bench: Bench = try .init(2 * try sizeOfOne());
    defer bench.deinit();

    const first = (try bench.read(one))[0].found.body;

    try testing.expectEqualStrings(&said, first.persona.description.?);

    _ = try bench.read(two);

    // The first is asked for again and is where it was, so the second goes.
    try testing.expectEqual(first, (try bench.read(one))[0].found.body);

    _ = try bench.read(three);

    try testing.expectEqualDeep(&[_]Reference{ one[0], three[0] }, bench.shelf.bodies.keys());
    try testing.expectEqual(first, (try bench.read(one))[0].found.body);
    try testing.expectEqual(2 * try sizeOfOne(), bench.shelf.size);
}

test "a command has all that it needs, or none where that is more than may lie here" {
    var bench: Bench = try .init(2 * try sizeOfOne());
    defer bench.deinit();

    // What another command left here is not in the way.
    _ = try bench.read(Bench.references[0..2]);

    for (try bench.read(Bench.references[1..])) |one| try testing.expectEqualStrings(&said, one.found.body.persona.description.?);
    for (try bench.read(&Bench.references), Bench.references) |one, reference| try testing.expectEqualDeep(kernel_zig.Input.Read{ .reference = reference, .found = .{ .lost = .full } }, one);

    // What was too much does not wait for the next command to be let go.
    try testing.expect(bench.shelf.size <= bench.shelf.capacity);
}

test "a command that needs too much is not read to its end" {
    const one = try sizeOfOne();

    var limited: std.heap.DebugAllocator(.{ .enable_memory_limit = true }) = .init;
    defer testing.expectEqual(.ok, limited.deinit()) catch unreachable;

    var bench: Bench = try .init(0);
    defer bench.deinit();

    var shelf: Shelf = .init(limited.allocator(), one);
    defer shelf.deinit();

    // The one that is too much is read, and no other after it.
    limited.requested_memory_limit = 5 * one / 2;

    for (try shelf.read(bench.arena.allocator(), &bench.storage, &Bench.references)) |read| try testing.expectEqual(.full, read.found.lost);
}

test "a version that is lost says why, and one that was removed is not kept" {
    var bench: Bench = try .init(std.math.maxInt(usize));
    defer bench.deinit();

    const first, const second, const third = Bench.references;
    const gone: Reference = .{ .definition = first.definition, .version = second.version };

    const read = try bench.read(&.{ gone, first });

    try testing.expectEqual(.not_found, read[0].found.lost);
    try testing.expectEqual(first, read[1].reference);
    try testing.expectEqual(.persona, std.meta.activeTag(read[1].found.body.*));

    _ = try bench.read(&Bench.references);

    // A version of another definition that has the same id is another.
    try testing.expectEqual(.not_found, (try bench.read(&.{gone}))[0].found.lost);

    bench.shelf.drop(gone.definition, gone.version);

    try testing.expectEqual(3, bench.shelf.bodies.count());

    bench.shelf.drop(second.definition, second.version);
    bench.shelf.drop(third.definition, null);

    try testing.expectEqualDeep(&[_]Reference{first}, bench.shelf.bodies.keys());

    bench.shelf.drop(first.definition, first.version);

    try testing.expectEqual(0, bench.shelf.size);
}

test "a failed allocation leaves the shelf with what it had" {
    const attempt = struct {
        fn attempt(gpa: Allocator, bench: *Bench) !void {
            var shelf: Shelf = .init(gpa, std.math.maxInt(usize));
            defer shelf.deinit();

            _ = try shelf.read(bench.arena.allocator(), &bench.storage, Bench.references[0..1]);
            _ = try shelf.read(bench.arena.allocator(), &bench.storage, &Bench.references);

            try testing.expectEqual(3, shelf.bodies.count());
        }
    }.attempt;

    var bench: Bench = try .init(0);
    defer bench.deinit();

    try testing.checkAllAllocationFailures(testing.allocator, attempt, .{&bench});
}
