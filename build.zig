// SPDX-License-Identifier: MPL-2.0

const std = @import("std");

const Import = std.Build.Module.Import;

/// Where the root of each module lies. A name is written once, here.
const source = struct {
    const protocol = "share/protocol/root.zig";
    const effects = "share/effects/root.zig";
    const kernel = "src/kernel/root.zig";
    const extensions = "src/extensions/root.zig";
    const runtime = "src/runtime/root.zig";
    const cli = "apps/cli/main.zig";

    const docs = "tests/docs.zig";
    const imports = "tests/imports.zig";
    const limit = "tests/limit.zig";
    const purity = "tests/purity.zig";
};

/// The module of that name in `source`, as another imports it.
fn module(
    b: *std.Build,
    comptime name: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    imports: []const Import,
) Import {
    return .{ .name = name, .module = b.createModule(.{
        .root_source_file = b.path(@field(source, name)),
        .target = target,
        .optimize = optimize,
        .imports = imports,
    }) };
}

/// The modules that perform no input or output, built for one target.
fn pure(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) [4]Import {
    const protocol = module(b, "protocol", target, optimize, &.{});
    const effects = module(b, "effects", target, optimize, &.{protocol});
    const kernel = module(b, "kernel", target, optimize, &.{ protocol, effects });
    const extensions = module(b, "extensions", target, optimize, &.{effects});

    return .{ protocol, effects, kernel, extensions };
}

/// What the build is asked for by name, beside the client.
const Steps = struct {
    tests: *std.Build.Step,
    check: *std.Build.Step,
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});

    // A plain build is a debug build; `--release` builds what ships, with
    // its safety checks kept.
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .safe });

    const filters = b.option(
        []const []const u8,
        "test-filter",
        "Run only the tests whose name contains one of these",
    ) orelse &.{};

    // What another package may import. It names neither a target nor an
    // optimization mode, so that it takes those of its importer.
    _ = b.addModule("protocol", .{ .root_source_file = b.path(source.protocol) });

    const native = pure(b, target, optimize);
    const protocol, _, _, _ = native;
    const runtime = module(b, "runtime", target, optimize, &native);
    const client = module(b, "cli", target, optimize, &.{ protocol, runtime });
    const cli = b.addExecutable(.{ .name = "arxile", .root_module = client.module });

    b.installArtifact(cli);

    const steps: Steps = .{
        .tests = b.step("test", "Run the tests, the scenarios, and the checks of purity, documents, and format"),
        .check = b.step("check", "Compile everything without running or installing it"),
    };

    const tested = native ++ [_]Import{ runtime, client };

    for (tested) |entry| {
        const tests = b.addTest(.{ .name = entry.name, .root_module = entry.module, .filters = filters });

        steps.tests.dependOn(&b.addRunArtifact(tests).step);
        steps.check.dependOn(&tests.step);
    }

    steps.check.dependOn(&cli.step);

    const format = b.addFmt(.{
        .paths = b.pathList(&.{ "apps", "build.zig", "build.zig.zon", "share", "src", "tests" }),
        .check = true,
    });

    steps.tests.dependOn(&format.step);

    // The documents, the manifest, and the flake lie outside every module,
    // so the check is handed each by its path.
    const docs = b.addObject(.{ .name = "docs", .root_module = module(b, "docs", target, .debug, &tested).module });

    for ([_][]const u8{ "build.zig.zon", "docs/cli.md", "docs/readme.md", "docs/requests.md", "nix/flake.nix" }) |path| {
        docs.root_module.addAnonymousImport(path, .{ .root_source_file = b.path(path) });
    }

    steps.tests.dependOn(&docs.step);
    steps.check.dependOn(&docs.step);

    expectNamed(b);
    addPurityCheck(b, steps);
    addScenarios(b, steps, cli);
}

/// Fails when a root does not name a file of the directory `test` beside it,
/// whose tests would then never run: nothing else reaches such a file but for
/// the scenes, which the others import.
fn expectNamed(b: *std.Build) void {
    const io = b.graph.io;
    const arena = b.graph.arena;

    b.dependOnDirectoryContents(b.path("src"));

    var src = b.root.openDir(io, "src", .{ .iterate = true }) catch |err| std.process.fatal("cannot open src: {t}", .{err});
    defer src.close(io);

    var files = src.walk(arena) catch @panic("OOM");

    while (files.next(io) catch |err| std.process.fatal("cannot list src: {t}", .{err})) |entry| {
        const path = std.mem.replaceOwned(u8, arena, entry.path, std.fs.path.sep_str, "/") catch @panic("OOM");

        if (entry.kind == .directory) b.dependOnDirectoryContents(b.path(b.fmt("src/{s}", .{path})));

        const owner, const file = std.mem.cut(u8, path, "/test/") orelse continue;

        if (!std.mem.endsWith(u8, file, ".zig") or std.mem.eql(u8, file, "scenes.zig")) continue;

        const root = b.fmt("{s}/root.zig", .{owner});

        b.dependOnFileContents(b.path(b.fmt("src/{s}", .{root})));

        const text = src.readFileAlloc(io, root, arena, .unlimited) catch |err| std.process.fatal("cannot read src/{s}: {t}", .{ root, err });

        if (std.mem.find(u8, text, b.fmt("@import(\"test/{s}\")", .{file})) == null) {
            std.process.fatal("src/{s} does not name test/{s}, whose tests would never run", .{ root, file });
        }
    }
}

/// The sessions of the command-line client, a directory each: the script
/// of the provider, the lines a client sends, and the lines it must receive.
const scenarios_path = "tests/scenarios";

/// Feeds each session to the command-line client, under a limit of time, and
/// compares what it writes. A fixed time and seed make the run repeat byte
/// for byte. The sessions are found and not listed, so the build is
/// configured anew when one appears or goes.
fn addScenarios(b: *std.Build, steps: Steps, cli: *std.Build.Step.Compile) void {
    const io = b.graph.io;

    const limit = b.addExecutable(.{ .name = "limit", .root_module = module(b, "limit", b.graph.host, .debug, &.{}).module });

    steps.check.dependOn(&limit.step);

    // The build puts an emulator before a client of another system, and
    // only where it runs that client itself.
    const native = cli.root_module.resolved_target.?.query.isNative();
    const sessions = b.path(scenarios_path);

    b.dependOnDirectoryContents(sessions);

    var scenarios = b.root.openDir(io, scenarios_path, .{ .iterate = true }) catch |err|
        std.process.fatal("cannot open {s}: {t}", .{ scenarios_path, err });
    defer scenarios.close(io);

    var entries = scenarios.iterate();

    while (entries.next(io) catch |err| std.process.fatal("cannot list {s}: {t}", .{ scenarios_path, err })) |entry| {
        if (entry.kind != .directory) continue;

        const session = sessions.path(b, entry.name);
        const run = b.addRunArtifact(if (native) limit else cli);

        if (native) run.addArtifactArg2(cli, .{});

        run.setName(b.fmt("scenario {s}", .{entry.name}));
        run.addArgs(&.{ "--time", "1700000000000", "--seed", "1", "--script" });
        run.addFileArg2(session.path(b, "script.json"), .{});
        run.setStdIn(.{ .lazy_path = session.path(b, "input.jsonl") });
        run.addCheck(.{ .expect_stdout_snapshot = session.path(b, "output.jsonl") });
        run.expectExitCode(0);

        steps.tests.dependOn(&run.step);
    }
}

/// Links the modules that must be pure into a WebAssembly module for a
/// target without an operating system, and fails when that module asks its
/// host for anything. Code that constructs input or output, spawns a thread,
/// or prints does not compile for the target; an external function, which
/// does compile, becomes an import and is caught there.
fn addPurityCheck(b: *std.Build, steps: Steps) void {
    const bare_target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding });

    // An optimizer could drop a call to the host before anyone sees it.
    const optimize: std.lang.Optimize = .debug;
    const bare = pure(b, bare_target, optimize);
    const linked = b.addExecutable(.{ .name = "purity", .root_module = module(b, "purity", bare_target, optimize, &bare).module });

    // The walk imports each module by a name of its own, and is told which
    // there are.
    const options = b.addOptions();

    var names: [bare.len][]const u8 = undefined;

    for (bare, &names) |entry, *name| name.* = entry.name;

    options.addOption([]const []const u8, "modules", &names);
    linked.root_module.addOptions("build", options);

    // The module has no entry point: its one export keeps the functions of
    // the modules in it.
    linked.entry = .disabled;
    linked.rdynamic = true;

    const imports = b.addExecutable(.{ .name = "imports", .root_module = module(b, "imports", b.graph.host, .debug, &.{}).module });

    const run = b.addRunArtifact(imports);

    run.addArtifactArg2(linked, .{});
    run.expectExitCode(0);

    const imports_tests = b.addTest(.{ .name = "imports", .root_module = imports.root_module });

    steps.tests.dependOn(&run.step);
    steps.tests.dependOn(&b.addRunArtifact(imports_tests).step);
    steps.check.dependOn(&imports_tests.step);
    steps.check.dependOn(&linked.step);
}
