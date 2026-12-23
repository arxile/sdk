// SPDX-License-Identifier: MPL-2.0

//! The command-line client: the protocol as lines of JSON over standard
//! input and output. It serves one client, as an operator, until the input
//! ends.

const std = @import("std");
const native = @import("runtime").native;

const usage =
    \\usage: arxile [--data <directory>] [--script <file>]
    \\              [--time <milliseconds>] [--seed <number>]
    \\       arxile [--data <directory>]
    \\              --endpoint <address> --format <name> --model <name>
    \\              [--key-env <variable> [--key-header <name>]]
    \\              [--quirk <name>]
    \\
    \\Speaks the protocol as lines of JSON: commands on standard input,
    \\responses and events on standard output.
    \\
    \\  --data <directory>     keep the trees and the definitions in files in
    \\                         <directory>, which are not encrypted; without
    \\                         it they end with the run
    \\
    \\  --script <file>        answer each generation from the script in <file>
    \\  --time <milliseconds>  start the clock at this time since the Unix epoch
    \\                         and move it one millisecond at every step
    \\  --seed <number>        derive every id from this number
    \\
    \\A run with --script, --time, and --seed repeats byte for byte.
    \\
    \\  --endpoint <address>   call the provider at <address> for each generation;
    \\                         https, or http to this machine alone
    \\  --format <name>        write the calls in this wire format: scripted,
    \\                         which is the default, anthropic,
    \\                         chat_completions, generate_content, or
    \\                         responses
    \\  --model <name>         ask for this model
    \\  --key-env <variable>   send the key held in this variable of the
    \\                         environment; a key is never an argument
    \\  --key-header <name>    send the key in this header and not in the one
    \\                         of the format; in authorization it is a
    \\                         bearer token
    \\  --quirk <name>         say what the endpoint does, once for each:
    \\                         prefill, it continues a reply that ends its
    \\                         request; max_tokens, it knows the limit of a
    \\                         reply only by that name; repeat_penalty, it
    \\                         knows the penalty of a repetition only by that
    \\                         name; sampling, it speaks anthropic and takes
    \\                         temperature, top_p, and top_k; system_inside,
    \\                         it takes a system text among the messages
    \\
;

// The text begins with every flag and has an entry for each, which holds each
// name that its flag takes. That it explains the name is left to who writes it.
comptime {
    // The text is searched anew for each name.
    @setEvalBranchQuota(100_000);

    const synopsis, _ = std.mem.cut(u8, usage, "\n\n").?;

    for (std.enums.values(Flag)) |flag| {
        _ = entry(flag);

        if (std.mem.find(u8, synopsis, @tagName(flag) ++ " <") == null) {
            @compileError("the usage text begins without `" ++ @tagName(flag) ++ "`");
        }
    }

    expectNames(.@"--format", native.Dialect);
    expectNames(.@"--quirk", native.Quirk);
}

/// What the usage text says of a flag, up to the next one.
fn entry(comptime flag: Flag) []const u8 {
    _, const from = std.mem.cut(u8, usage, "\n  " ++ @tagName(flag) ++ " ") orelse
        @compileError("the usage text does not explain `" ++ @tagName(flag) ++ "`");

    const text, _ = std.mem.cut(u8, from, "\n  --") orelse return from;

    return text;
}

fn expectNames(comptime flag: Flag, comptime Named: type) void {
    for (@typeInfo(Named).@"enum".field_names) |name| {
        var words = std.mem.tokenizeAny(u8, entry(flag), " ,;.:()\n");

        while (words.next()) |word| {
            if (std.mem.eql(u8, word, name)) break;
        } else @compileError("the usage text of `" ++ @tagName(flag) ++ "` does not name `" ++ name ++ "`");
    }
}

/// The bytes of memory the changes of a session may take when no
/// directory keeps them.
const storage_len: usize = 1 << 30;

/// The bytes of a script. The file is the user's own; the bound only keeps
/// a wrong path from filling the memory.
const script_len: usize = 64 << 20;

pub const Flag = enum {
    @"--data",
    @"--script",
    @"--time",
    @"--seed",
    @"--endpoint",
    @"--format",
    @"--model",
    @"--key-env",
    @"--key-header",
    @"--quirk",
};

const Arguments = struct {
    data: ?[]const u8 = null,
    script: ?[]const u8 = null,
    time: ?i64 = null,
    seed: ?u64 = null,
    endpoint: ?[]const u8 = null,
    format: native.Dialect = .scripted,
    target: native.Target = .{},
    key_env: ?[]const u8 = null,
    key_header: ?[]const u8 = null,

    fn parse(args: []const [:0]const u8) error{Invalid}!Arguments {
        var arguments: Arguments = .{};
        var at: usize = 0;

        while (at < args.len) : (at += 2) {
            const flag = std.meta.stringToEnum(Flag, args[at]) orelse return error.Invalid;

            if (at + 1 == args.len) return error.Invalid;

            const value = args[at + 1];

            switch (flag) {
                .@"--data" => arguments.data = value,
                .@"--script" => arguments.script = value,
                .@"--time" => arguments.time = std.fmt.parseInt(i64, value, 10) catch return error.Invalid,
                .@"--seed" => arguments.seed = std.fmt.parseInt(u64, value, 10) catch return error.Invalid,
                .@"--endpoint" => arguments.endpoint = value,
                .@"--format" => arguments.format = std.meta.stringToEnum(native.Dialect, value) orelse return error.Invalid,
                // The nodes keep the name, so it has to be text.
                .@"--model" => arguments.target.model = if (std.unicode.utf8ValidateSlice(value)) value else return error.Invalid,
                .@"--key-env" => arguments.key_env = value,
                .@"--key-header" => arguments.key_header = value,
                .@"--quirk" => switch (std.meta.stringToEnum(native.Quirk, value) orelse return error.Invalid) {
                    inline else => |quirk| @field(arguments.target.quirks, @tagName(quirk)) = true,
                },
            }
        }

        // A generation is answered from a script or by a provider, and a
        // key has nowhere to go without an endpoint.
        if (arguments.endpoint == null and arguments.key_env != null) return error.Invalid;

        if (arguments.key_env == null and arguments.key_header != null) return error.Invalid;

        if (arguments.endpoint != null and arguments.script != null) return error.Invalid;

        // A provider answers no call that names no model.
        if (arguments.format != .scripted and arguments.target.model.len == 0) return error.Invalid;

        return arguments;
    }

    /// How the key travels where the user says so. In `authorization` a key
    /// is a bearer token.
    fn travels(arguments: Arguments) ?native.Key {
        const header = arguments.key_header orelse return null;
        const bearer = std.ascii.eqlIgnoreCase(header, native.Key.bearer.header);

        return .{ .header = header, .prefix = if (bearer) native.Key.bearer.prefix else "" };
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    const arguments = Arguments.parse(args[1..]) catch {
        try std.Io.File.stderr().writeStreamingAll(init.io, usage);

        std.process.exit(2);
    };

    var runtime: native.Runtime = .init(init.gpa, init.io, .{}, .{
        .clock = if (arguments.time) |start|
            .{ .stepping = start }
        else
            .{ .system = .{ .io = init.io, .zone = try .ofSystem(arena, init.io) } },
        .entropy = if (arguments.seed) |seed| .{ .seeded = .init(seed) } else .{ .system = init.io },
        .storage = storage(init, arguments),
        .transport = try transport(init, arguments),
    }, .{
        .format = arguments.format.format(),
        .target = arguments.target,
    });
    defer runtime.deinit();

    const line = try arena.alloc(u8, runtime.options.line_len + native.line_end_len);

    var out: [4096]u8 = undefined;
    var stdin = std.Io.File.stdin().readerStreaming(init.io, line);
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &out);

    // The process is local to its user, who may see and do everything.
    try native.serve(&runtime, .operator, &stdin.interface, &stdout.interface);
}

/// Where the trees are kept: in the directory of the user, or else in
/// memory.
fn storage(init: std.process.Init, arguments: Arguments) native.storage.Storage {
    const path = arguments.data orelse return .{ .memory = .init(init.gpa, storage_len) };

    const files = native.storage.Files.init(init.gpa, init.io, .cwd(), path) catch |err| switch (err) {
        error.InUse => std.process.fatal("another process keeps its trees in {q}", .{path}),
        else => std.process.fatal("cannot keep the trees in {q}: {t}", .{ path, err }),
    };

    return .{ .files = files };
}

/// What carries the calls: a provider at the endpoint, or else the script.
fn transport(init: std.process.Init, arguments: Arguments) std.mem.Allocator.Error!native.transport.Transport {
    const arena = init.arena.allocator();

    if (arguments.endpoint) |address| {
        const key: ?[]const u8 = if (arguments.key_env) |variable| key: {
            const held = init.environ_map.get(variable) orelse "";

            if (held.len == 0) std.process.fatal("the variable {q} holds no key", .{variable});

            break :key held;
        } else null;

        const endpoint = native.transport.http.Endpoint.init(address, key, arguments.travels()) catch |err| switch (err) {
            // The address is not repeated: what is wrong with it may be a
            // password written into it.
            error.InvalidAddress => std.process.fatal("{t} takes an address such as https://host/path", .{Flag.@"--endpoint"}),
            error.PlainAddress => std.process.fatal("{q} is plain HTTP to another machine; use https", .{address}),
            error.InvalidKey => std.process.fatal("the variable {q} holds what is no key, such as the end of a line", .{
                arguments.key_env.?,
            }),
            // The value is not repeated: a header written out whole holds
            // the key.
            error.InvalidHeader => std.process.fatal("{t} takes the name of a header alone, such as api-key", .{Flag.@"--key-header"}),
        };

        return .{ .http = .init(init.gpa, init.io, endpoint, .{}) };
    }

    const script: []const native.transport.scripted.Answer = if (arguments.script) |path| script: {
        const text = std.Io.Dir.cwd().readFileAlloc(init.io, path, arena, .limited(script_len)) catch |err|
            std.process.fatal("cannot read the script {q}: {t}", .{ path, err });

        break :script native.transport.scripted.parse(arena, text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidScript => std.process.fatal("{q} is not a script", .{path}),
        };
    } else &.{};

    return .{ .scripted = .init(init.gpa, script) };
}

const testing = std.testing;

test "the arguments are flags, each with its value" {
    const arguments = try Arguments.parse(&.{ "--seed", "7", "--script", "answers.json", "--time", "1700000000000", "--data", "trees" });

    try testing.expectEqualStrings("trees", arguments.data.?);
    try testing.expectEqualStrings("answers.json", arguments.script.?);
    try testing.expectEqual(1_700_000_000_000, arguments.time.?);
    try testing.expectEqual(7, arguments.seed.?);
    try testing.expectEqual(Arguments{}, try Arguments.parse(&.{}));
}

test "a provider is an endpoint, a format, and a model, with a key and quirks when it has them" {
    const arguments = try Arguments.parse(&.{
        "--endpoint",   "https://api.example.com",
        "--format",     "anthropic",
        "--model",      "a-model",
        "--key-env",    "EXAMPLE_KEY",
        "--key-header", "authorization",
        "--quirk",      "prefill",
    });

    try testing.expectEqualStrings("https://api.example.com", arguments.endpoint.?);
    try testing.expectEqual(.anthropic, arguments.format);
    try testing.expectEqualStrings("a-model", arguments.target.model);
    try testing.expectEqualStrings("EXAMPLE_KEY", arguments.key_env.?);
    try testing.expectEqualStrings("authorization", arguments.key_header.?);
    try testing.expectEqual(native.Target{ .model = arguments.target.model, .quirks = .{ .prefill = true } }, arguments.target);

    const local = try Arguments.parse(&.{
        "--endpoint", "http://127.0.0.1:8080/v1",
        "--format",   "chat_completions",
        "--model",    "a-model",
        "--quirk",    "max_tokens",
        "--quirk",    "prefill",
    });

    try testing.expectEqual(.chat_completions, local.format);
    try testing.expectEqual(null, local.key_env);
    try testing.expect(local.target.quirks.prefill and local.target.quirks.max_tokens);

    // A real format reads a script as well, which answers it as a
    // provider would.
    _ = try Arguments.parse(&.{ "--format", "anthropic", "--model", "a-model", "--script", "answers.json" });
}

test "an unknown flag, a missing value, and a value that is no number are refused" {
    const invalid = [_][]const [:0]const u8{
        &.{"--help"},
        &.{"--script"},
        &.{ "--seed", "seven" },
        &.{ "--time", "1e3" },
        &.{ "--seed", "-1" },
        &.{ "--format", "telepathy" },
        &.{ "--quirk", "charm" },
    };

    for (invalid) |args| {
        try testing.expectError(error.Invalid, Arguments.parse(args));
    }
}

test "a key is a bearer token in one header and stands alone in any other" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "authorization", "Bearer " },
        .{ "Authorization", "Bearer " },
        .{ "api-key", "" },
    };

    for (cases) |case| {
        const header, const prefix = case;
        const travels = (Arguments{ .key_header = header }).travels().?;

        try testing.expectEqualStrings(header, travels.header);
        try testing.expectEqualStrings(prefix, travels.prefix);
    }

    try testing.expectEqual(null, (Arguments{}).travels());
}

test "flags that do not go together are refused" {
    const invalid = [_][]const [:0]const u8{
        // A key without an endpoint to send it to.
        &.{ "--key-env", "EXAMPLE_KEY" },
        // A header for a key without the key.
        &.{ "--endpoint", "https://api.example.com", "--key-header", "api-key" },
        // A script and a provider for the same generations.
        &.{ "--endpoint", "https://api.example.com", "--script", "answers.json" },
        // A model whose name is no text.
        &.{ "--model", "\xff" },
        // A format of a provider without a model.
        &.{ "--endpoint", "https://api.example.com", "--format", "anthropic" },
    };

    for (invalid) |args| {
        try testing.expectError(error.Invalid, Arguments.parse(args));
    }
}
