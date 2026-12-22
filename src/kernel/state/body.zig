// SPDX-License-Identifier: MPL-2.0

//! The body of a version as it comes from a client: checked, and with an
//! id for each element that has none. It is a value of the protocol, so it
//! is walked by its type, and a field that the protocol gains is bounded
//! here without a word.

const std = @import("std");
const protocol = @import("protocol");

const ids = @import("../ids.zig");

const Allocator = std.mem.Allocator;
const ElementId = protocol.id.ElementId;
const definition = protocol.definition;

pub const Error = error{InvalidParams} || Allocator.Error;

/// Copies what holds an id into the arena of the walk. The texts stay where
/// they are.
pub const Walk = struct {
    arena: Allocator,
    ids: *ids.Source,
    /// How many elements the lists still to come may hold.
    left: usize,

    /// A value of the protocol with every element named.
    pub fn take(walk: *Walk, value: anytype) Error!@TypeOf(value) {
        const T = @TypeOf(value);

        // An id is a value and holds no text.
        if (std.meta.hasFn(T, "jsonStringify")) return value;

        switch (@typeInfo(T)) {
            .bool, .int, .@"enum", .void => return value,
            .optional => return if (value) |present| try walk.take(present) else null,
            .pointer => |info| {
                if (info.child != u8) return walk.list(info.child, value);

                return if (std.unicode.utf8ValidateSlice(value)) value else error.InvalidParams;
            },
            .@"struct" => |info| {
                var taken = value;

                inline for (info.field_names) |name| @field(taken, name) = try walk.take(@field(value, name));

                return taken;
            },
            .@"union" => switch (value) {
                inline else => |payload, tag| return @unionInit(T, @tagName(tag), try walk.take(payload)),
            },
            else => @compileError("a definition has no form for " ++ @typeName(T)),
        }
    }

    fn list(walk: *Walk, comptime Element: type, elements: []const Element) Error![]const Element {
        if (elements.len > walk.left) return error.InvalidParams;

        walk.left -= elements.len;

        const taken = try walk.arena.alloc(Element, elements.len);

        for (elements, taken) |element, *copy| copy.* = try walk.take(element);

        if (@typeInfo(Element) == .@"struct" and @hasField(Element, "id")) {
            if (@FieldType(Element, "id") == ?ElementId) try walk.identify(Element, taken);
        }

        return taken;
    }

    /// Two elements of one list never share an id, or a client could not
    /// tell which of them a later version changed.
    fn identify(walk: *Walk, comptime Element: type, elements: []Element) Error!void {
        var used: std.array_hash_map.Auto(ElementId, void) = .empty;

        try used.ensureTotalCapacity(walk.arena, elements.len);

        for (elements) |element| {
            const given = element.id orelse continue;

            if (used.getOrPutAssumeCapacity(given).found_existing) return error.InvalidParams;
        }

        for (elements) |*element| {
            while (element.id == null) {
                const id = walk.ids.next(ElementId);

                if (!used.getOrPutAssumeCapacity(id).found_existing) element.id = id;
            }
        }
    }
};

/// The greetings of the card that a lorebook lies in.
const Greetings = std.array_hash_map.Auto(ElementId, void);

/// Whether the values of a body mean something, which their types do not
/// say. Every element of `body` has its id. `arena` holds what the check
/// needs.
pub fn sound(arena: Allocator, body: definition.Body) Allocator.Error!bool {
    switch (body) {
        .card => |card| {
            for (card.assets) |asset| {
                if (!named(asset)) return false;
            }

            const book = card.lorebook orelse return true;

            var greetings: Greetings = .empty;

            try greetings.ensureTotalCapacity(arena, card.greetings.len);

            for (card.greetings) |greeting| greetings.putAssumeCapacityNoClobber(greeting.id.?, {});

            return soundBook(book, greetings);
        },
        .lorebook => |book| return soundBook(book, .empty),
        .parameters => |parameters| {
            // An empty text would end every reply before it begins.
            for (parameters.stop) |stop| {
                if (stop.len == 0) return false;
            }

            return true;
        },
        .persona => |persona| {
            for (persona.assets) |asset| {
                if (!named(asset)) return false;
            }

            return if (persona.lorebook) |book| soundBook(book, .empty) else true;
        },
        .prompt => return true,
    }
}

fn named(asset: definition.Asset) bool {
    return asset.kind.len != 0 and asset.name.len != 0;
}

fn soundBook(book: definition.Lorebook, greetings: Greetings) bool {
    for (book.entries) |entry| {
        if (!soundKeys(entry.keys)) return false;

        for (entry.filters) |filter| {
            if (!soundKeys(filter.keys)) return false;
        }

        if ((entry.chance orelse 0) > 100) return false;

        if (entry.every) |count| {
            if (count.number == 0) return false;
        }

        if (entry.group) |group| {
            if (group.name.len == 0) return false;
        }

        if (entry.greeting) |id| {
            if (!greetings.contains(id)) return false;
        }
    }

    return true;
}

/// An empty key would be said by every text.
fn soundKeys(keys: []const definition.Lorebook.Key) bool {
    for (keys) |key| {
        const text = switch (key) {
            .plain => |plain| plain,
            .pattern => |pattern| pattern.text,
        };

        if (text.len == 0) return false;
    }

    return true;
}
