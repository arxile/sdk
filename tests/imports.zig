// SPDX-License-Identifier: MPL-2.0

//! Fails when a WebAssembly module imports anything. A module that performs
//! no input or output asks its host for nothing, so its import section is
//! empty or absent.

const std = @import("std");

const Malformed = error{Malformed};

/// The id of the import section (WebAssembly 1.0, section 5.5.2).
const import_section = 2;

/// The module file is produced by the build, not taken from outside; the
/// limit only bounds a mistake.
const max_module_len = 256 << 20;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    if (args.len != 2) return error.ExpectedOnePath;

    const module = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(max_module_len));
    const count = try importCount(module);

    if (count != 0) {
        std.debug.print("{s} imports {d} symbols from its host\n", .{ args[1], count });

        return error.ModuleImports;
    }
}

/// The number of imports the module declares.
fn importCount(module: []const u8) Malformed!u32 {
    const header = "\x00asm\x01\x00\x00\x00";

    if (!std.mem.startsWith(u8, module, header)) return error.Malformed;

    var rest = module[header.len..];

    while (rest.len != 0) {
        const id = rest[0];

        rest = rest[1..];

        const len = try takeU32(&rest);

        if (len > rest.len) return error.Malformed;

        var section = rest[0..len];

        if (id == import_section) return takeU32(&section);

        rest = rest[len..];
    }

    return 0;
}

/// Takes one unsigned LEB128 number of at most 32 bits from the front.
fn takeU32(bytes: *[]const u8) Malformed!u32 {
    var value: u32 = 0;

    for (0..5) |index| {
        if (index == bytes.len) return error.Malformed;

        const byte = bytes.*[index];
        const low: u32 = byte & 0x7f;

        // The fifth byte holds the top four bits and ends the number.
        if (index == 4 and byte > 0x0f) return error.Malformed;

        value |= low << @intCast(index * 7);

        if (byte & 0x80 == 0) {
            bytes.* = bytes.*[index + 1 ..];

            return value;
        }
    }

    return error.Malformed;
}

const testing = std.testing;

test "a module without an import section imports nothing" {
    try testing.expectEqual(0, try importCount("\x00asm\x01\x00\x00\x00"));

    // A type section and nothing else.
    try testing.expectEqual(0, try importCount("\x00asm\x01\x00\x00\x00" ++ "\x01\x04\x01\x60\x00\x00"));
}

test "the imports of a module are counted" {
    // A type section, then an import section with one function, `env.f`.
    const module = "\x00asm\x01\x00\x00\x00" ++ "\x01\x04\x01\x60\x00\x00" ++ "\x02\x09\x01\x03env\x01f\x00\x00";

    try testing.expectEqual(1, try importCount(module));
}

test "a file that is not a module is refused" {
    try testing.expectError(error.Malformed, importCount("not a module"));
    try testing.expectError(error.Malformed, importCount("\x00asm\x01\x00\x00\x00" ++ "\x02\x7f"));
    try testing.expectError(error.Malformed, importCount("\x00asm\x01\x00\x00\x00" ++ "\x02\xff\xff\xff\xff\xff"));
}

test "a number of several bytes is read whole" {
    var bytes: []const u8 = "\xe5\x8e\x26rest";

    try testing.expectEqual(624485, try takeU32(&bytes));
    try testing.expectEqualStrings("rest", bytes);
}
