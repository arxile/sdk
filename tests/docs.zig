// SPDX-License-Identifier: MPL-2.0

//! The check that the documents name what the code has, which is made while
//! this file compiles. What a document says of a name is left to who writes
//! it.

const std = @import("std");
const native = @import("runtime").native;
const protocol = @import("protocol");

const Flag = @import("cli").Flag;

const names = std.meta.fieldNames;

const readme: Document = .{ .path = "docs/readme.md", .text = @embedFile("readme.md") };
const client: Document = .{ .path = "docs/cli.md", .text = @embedFile("cli.md") };

comptime {
    // A document is searched anew for each row.
    @setEvalBranchQuota(1_000_000);

    readme.expect(listed("Commands", protocol.command.Name));
    readme.expect(listed("Events", protocol.event.Name));
    readme.expect(listed("Notices", protocol.notice.Name));
    readme.expect(listed("Failures", protocol.failure.Code));

    for (names(Flag)) |flag| client.expect("| `" ++ flag ++ " <");
    for (names(native.Quirk)) |quirk| client.expect("| `" ++ quirk ++ "` |");

    // The first is the scripted one, which speaks no API.
    for (names(native.Dialect)[1..]) |format| client.expect("| `" ++ format ++ "` |");
}

const Document = struct {
    path: []const u8,
    text: []const u8,

    /// `row` is a row of a table, or what one begins with.
    fn expect(comptime document: Document, comptime row: []const u8) void {
        if (std.mem.find(u8, document.text, "\n" ++ row) == null) {
            @compileError("`" ++ document.path ++ "` has no row\n" ++ row);
        }
    }
};

/// The row that lists every name of `Name` in its order.
fn listed(comptime head: []const u8, comptime Name: type) []const u8 {
    var row: []const u8 = "| " ++ head ++ " | ";

    for (names(Name), 0..) |name, index| row = row ++ (if (index == 0) "`" else ", `") ++ name ++ "`";

    return row ++ " |";
}
