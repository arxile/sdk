// SPDX-License-Identifier: MPL-2.0

//! The check that the documents name what the code has, and say its numbers,
//! which is made while this file compiles. What a document says of a name is
//! left to who writes it.

const std = @import("std");
const effects = @import("effects");
const kernel = @import("kernel");
const native = @import("runtime").native;
const protocol = @import("protocol");

const Flag = @import("cli").Flag;
const Prompt = protocol.definition.Prompt;
const Written = native.transport.scripted.Written;
const limit = @import("limit.zig").limit;
const manifest = @import("build.zig.zon");
const model = protocol.model;
const print = std.fmt.comptimePrint;

const client: Document = .of("docs/cli.md");
const flake: Document = .of("nix/flake.nix");
const readme: Document = .of("docs/readme.md");
const requests: Document = .of("docs/requests.md");

comptime {
    // A document is searched anew for each text.
    @setEvalBranchQuota(1_000_000);

    readme.expect(row("Commands", protocol.command.Name));
    readme.expect(row("Events", protocol.event.Name));
    readme.expect(row("Notices", protocol.notice.Name));
    readme.expect(row("Failures", protocol.failure.Code));

    // What `chat.bind` sets.
    for (.{ model.Binding.Human, model.Binding.Character, model.Budget }) |Set| {
        for (names(Set)) |member| readme.expect("`" ++ member ++ "`");
    }

    client.expectTable("Flag", names(Flag));
    client.expectTable("Quirk", names(native.Quirk));
    client.expectTable("Parameter", names(effects.Parameters));
    // The first is the scripted one, which speaks no API.
    client.expectTable("Format", names(native.Dialect)[1..]);

    for (names(native.storage.Shelf)) |shelf| client.expect("\n<directory>/" ++ shelf ++ "/<id of the ");
    for (names(Written)) |step| client.expect("\n| `{\"" ++ step ++ "\": ");
    for (names(effects.Item)) |item| client.expect("\n| `{\"send\": {\"" ++ item ++ "\": ");

    // A fault of the core is none that a provider makes.
    for (names(effects.Category)) |category| {
        const document = if (std.mem.eql(u8, category, "internal")) readme else client;

        document.expect("ails as `" ++ category ++ "`");
    }

    for (names(kernel.Macro)) |macro| requests.expectMacro(macro);
    for (names(kernel.Macro.Letters)) |letters| requests.expect("`" ++ letters ++ "`");
    for (names(Prompt.Phrases)) |phrase| requests.expect("`" ++ phrase ++ "`");
    for (names(Prompt.Text.Way)) |way| requests.expect("`instructions." ++ way ++ "`");

    requests.expectTable("Slot", names(Prompt.Slot));

    // What a request without a prompt holds stands there in its order.
    var order: [kernel.standard.len][]const u8 = undefined;

    for (kernel.standard, &order) |part, *name| name.* = @tagName(part.what.slot);

    requests.expect("in the order " ++ listed(&order) ++ ", and no other text.");
}

// The numbers are those of a host that says nothing otherwise.
comptime {
    @setEvalBranchQuota(1_000_000);

    const limits: kernel.Limits = .{};
    const silence = (native.transport.http.Limits{}).silence.toSeconds();
    const keep = (model.Budget{ .window = 2, .reserve = 1 }).keep;

    readme.expect(print("The version of the protocol is {d}", .{protocol.version}));
    readme.expect("The build needs Zig " ++ manifest.minimum_zig_version ++ ".");
    readme.expect(print("which is {d} unless it says otherwise", .{limits.references}));
    readme.expectWords("which is half when left out", 500, keep);

    client.expect("cut at " ++ grouped(limits.fault_len) ++ " bytes");
    client.expectWords("stays silent for two minutes", 2 * std.time.s_per_min, silence);

    requests.expect(print("A depth above {0d}, unless the host says otherwise, counts as {0d}.", .{limits.depth}));
    requests.expect(print("which is {d} bytes unless the host says otherwise", .{limits.name_len}));
    requests.expect("a throw of up to " ++ grouped(kernel.Macro.max_dice) ++ " dice");

    // A test is given by a flag what a scenario is given by `limit.zig`.
    for (.{ flake, readme }) |document| document.expect(print("--test-timeout {d}s", .{limit.toSeconds()}));

    readme.expectWords("runs for longer than a minute", std.time.s_per_min, limit.toSeconds());
}

/// The names of the fields of a type, whatever its kind.
fn names(comptime T: type) []const [:0]const u8 {
    return @typeInfo(std.meta.FieldEnum(T)).@"enum".field_names;
}

const Document = struct {
    path: []const u8,
    text: []const u8,

    fn of(comptime path: []const u8) Document {
        return .{ .path = path, .text = @embedFile(path) };
    }

    fn expect(comptime document: Document, comptime text: []const u8) void {
        if (std.mem.find(u8, document.text, text) == null) {
            @compileError("`" ++ document.path ++ "` does not have the text\n" ++ text);
        }
    }

    /// For a number that the document writes in words, which mean `meant`.
    fn expectWords(comptime document: Document, comptime words: []const u8, comptime meant: i64, comptime has: i64) void {
        document.expect(words);

        if (has != meant) @compileError(print("`{s}` says `{s}`, and the code has {d}", .{ document.path, words, has }));
    }

    /// Expects that the first column of the table under `head` has the names
    /// of `expected` and no other. A cell may hold several.
    fn expectTable(comptime document: Document, comptime head: []const u8, comptime expected: []const []const u8) void {
        const place = "the table of `" ++ head ++ "` in `" ++ document.path ++ "`";

        _, const from = std.mem.cut(u8, document.text, "\n| " ++ head ++ " |") orelse @compileError(place ++ " is not there");
        const table, _ = std.mem.cut(u8, from, "\n\n") orelse .{ from, "" };

        var found: []const []const u8 = &.{};
        var rows = std.mem.splitSequence(u8, table, "\n| ");

        // What is left of the row of the heads.
        _ = rows.next();

        while (rows.next()) |cells| {
            var cell = std.mem.tokenizeAny(u8, cells[0..std.mem.find(u8, cells, " |").?], "`, ");

            // What a flag takes stands behind its name.
            while (cell.next()) |name| {
                if (name[0] != '<') found = found ++ .{name};
            }
        }

        for (expected) |name| {
            if (!among(name, found)) @compileError(place ++ " does not name `" ++ name ++ "`");
        }

        for (found) |name| {
            if (!among(name, expected)) @compileError(place ++ " names `" ++ name ++ "`, which the code does not have");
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

fn among(comptime name: []const u8, comptime all: []const []const u8) bool {
    for (all) |one| {
        if (std.mem.eql(u8, one, name)) return true;
    }

    return false;
}

/// The row of a table that lists every name of `Name` in its order.
fn row(comptime head: []const u8, comptime Name: type) []const u8 {
    return "\n| " ++ head ++ " | " ++ listed(names(Name)) ++ " |";
}

/// Names as a document lists them.
fn listed(comptime all: []const []const u8) []const u8 {
    var text: []const u8 = "";

    for (all, 0..) |name, index| text = text ++ (if (index == 0) "`" else ", `") ++ name ++ "`";

    return text;
}

/// A number with a comma between its thousands, as the documents write one.
fn grouped(comptime number: usize) []const u8 {
    return if (number < 1000) print("{d}", .{number}) else grouped(number / 1000) ++ print(",{d:0>3}", .{number % 1000});
}
