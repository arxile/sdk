// SPDX-License-Identifier: MPL-2.0

//! The check that the documents name what the code has, which is made while
//! this file compiles. What a document says of a name is left to who writes
//! it.

const std = @import("std");
const effects = @import("effects");
const kernel = @import("kernel");
const native = @import("runtime").native;
const protocol = @import("protocol");

const Flag = @import("cli").Flag;
const Prompt = protocol.definition.Prompt;

const readme: Document = .{ .path = "docs/readme.md", .text = @embedFile("readme.md") };
const client: Document = .{ .path = "docs/cli.md", .text = @embedFile("cli.md") };
const requests: Document = .{ .path = "docs/requests.md", .text = @embedFile("requests.md") };

comptime {
    // A document is searched anew for each text.
    @setEvalBranchQuota(1_000_000);

    readme.expect(row("Commands", protocol.command.Name));
    readme.expect(row("Events", protocol.event.Name));
    readme.expect(row("Notices", protocol.notice.Name));
    readme.expect(row("Failures", protocol.failure.Code));
    readme.expect(std.fmt.comptimePrint("The version of the protocol is {d}", .{protocol.version}));

    for (names(Flag)) |flag| client.expect("\n| `" ++ flag ++ " <");
    for (names(native.Quirk)) |quirk| client.expect("\n| `" ++ quirk ++ "` |");
    for (names(effects.Item)) |item| client.expect("\n| `{\"send\": {\"" ++ item ++ "\": ");

    // The first is the scripted one, which speaks no API.
    for (names(native.Dialect)[1..]) |format| client.expect("\n| `" ++ format ++ "` |");

    for (names(kernel.Macro)) |macro| requests.expectMacro(macro);
    for (names(Prompt.Slot)) |slot| requests.expect("`" ++ slot ++ "`");
    for (names(Prompt.Phrases)) |phrase| requests.expect("`" ++ phrase ++ "`");
}

/// The names of the fields of a type, whatever its kind.
fn names(comptime T: type) []const [:0]const u8 {
    return @typeInfo(std.meta.FieldEnum(T)).@"enum".field_names;
}

const Document = struct {
    path: []const u8,
    text: []const u8,

    fn expect(comptime document: Document, comptime text: []const u8) void {
        if (std.mem.find(u8, document.text, text) == null) {
            @compileError("`" ++ document.path ++ "` does not have the text\n" ++ text);
        }
    }

    /// A macro is written as those who made it write it, so it is found
    /// whatever the case. Its name may begin that of another.
    fn expectMacro(comptime document: Document, comptime macro: []const u8) void {
        const text = "`{{" ++ macro;

        var at: usize = 0;

        while (std.ascii.findIgnoreCasePos(document.text, at, text)) |found| {
            at = found + text.len;

            if (!std.ascii.isAlphanumeric(document.text[at])) return;
        }

        @compileError("`" ++ document.path ++ "` does not have the macro `" ++ macro ++ "`");
    }
};

/// The row of a table that lists every name of `Name` in its order.
fn row(comptime head: []const u8, comptime Name: type) []const u8 {
    var text: []const u8 = "\n| " ++ head ++ " | ";

    for (names(Name), 0..) |name, index| text = text ++ (if (index == 0) "`" else ", `") ++ name ++ "`";

    return text ++ " |";
}
