// SPDX-License-Identifier: MPL-2.0

const std = @import("std");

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

/// The modules that perform no input or output, built for one target.
const Pure = struct {
    protocol: *std.Build.Module,
    effects: *std.Build.Module,
    kernel: *std.Build.Module,
    extensions: *std.Build.Module,

    fn create(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) Pure {
        const protocol = b.createModule(.{
            .root_source_file = b.path(source.protocol),
            .target = target,
            .optimize = optimize,
        });

        const effects = b.createModule(.{
            .root_source_file = b.path(source.effects),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "protocol", .module = protocol },
            },
        });

        const kernel = b.createModule(.{
            .root_source_file = b.path(source.kernel),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "protocol", .module = protocol },
                .{ .name = "effects", .module = effects },
            },
        });

        const extensions = b.createModule(.{
            .root_source_file = b.path(source.extensions),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "effects", .module = effects },
            },
        });

        return .{
            .protocol = protocol,
            .effects = effects,
            .kernel = kernel,
            .extensions = extensions,
        };
    }

    fn imports(pure: Pure) [4]std.Build.Module.Import {
        return .{
            .{ .name = "protocol", .module = pure.protocol },
            .{ .name = "effects", .module = pure.effects },
            .{ .name = "kernel", .module = pure.kernel },
            .{ .name = "extensions", .module = pure.extensions },
        };
    }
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

    const native: Pure = .create(b, target, optimize);

    const runtime = b.createModule(.{
        .root_source_file = b.path(source.runtime),
        .target = target,
        .optimize = optimize,
        .imports = &native.imports(),
    });

    const cli = b.addExecutable(.{
        .name = "arxile",
        .root_module = b.createModule(.{
            .root_source_file = b.path(source.cli),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "protocol", .module = native.protocol },
                .{ .name = "runtime", .module = runtime },
            },
        }),
    });

    b.installArtifact(cli);

    const test_step = b.step("test", "Run the tests, the scenarios, and the checks of purity, documents, and format");
    const check_step = b.step("check", "Compile everything without running or installing it");

    const tested = native.imports() ++ [_]std.Build.Module.Import{
        .{ .name = "runtime", .module = runtime },
        .{ .name = "cli", .module = cli.root_module },
    };

    for (tested) |entry| {
        const tests = b.addTest(.{ .name = entry.name, .root_module = entry.module, .filters = filters });

        test_step.dependOn(&b.addRunArtifact(tests).step);
        check_step.dependOn(&tests.step);
    }

    check_step.dependOn(&cli.step);

    const format = b.addFmt(.{
        .paths = b.pathList(&.{ "apps", "build.zig", "build.zig.zon", "share", "src", "tests" }),
        .check = true,
    });

    test_step.dependOn(&format.step);

    // The documents lie outside every module, so the check is handed them
    // by name.
    const docs = b.addObject(.{
        .name = "docs",
        .root_module = b.createModule(.{
            .root_source_file = b.path(source.docs),
            .target = target,
            .optimize = .debug,
            .imports = &tested,
        }),
    });

    docs.root_module.addAnonymousImport("readme.md", .{ .root_source_file = b.path("docs/readme.md") });
    docs.root_module.addAnonymousImport("cli.md", .{ .root_source_file = b.path("docs/cli.md") });
    docs.root_module.addAnonymousImport("requests.md", .{ .root_source_file = b.path("docs/requests.md") });

    test_step.dependOn(&docs.step);
    check_step.dependOn(&docs.step);

    addPurityCheck(b, test_step, check_step);
    addScenarios(b, test_step, check_step, cli);
}

/// The sessions of the command-line client, a directory each: the script
/// of the provider, the lines a client sends, and the lines it must receive.
const scenarios_path = "tests/scenarios";

/// Feeds each session to the command-line client, under a limit of time, and
/// compares what it writes. A fixed time and seed make the run repeat byte
/// for byte. The sessions are found and not listed, so the build is
/// configured anew when one appears or goes.
fn addScenarios(b: *std.Build, test_step: *std.Build.Step, check_step: *std.Build.Step, cli: *std.Build.Step.Compile) void {
    const io = b.graph.io;

    const limit = b.addExecutable(.{
        .name = "limit",
        .root_module = b.createModule(.{
            .root_source_file = b.path(source.limit),
            .target = b.graph.host,
            .optimize = .debug,
        }),
    });

    check_step.dependOn(&limit.step);

    const sessions = b.path(scenarios_path);

    b.dependOnDirectoryContents(sessions);

    var scenarios = b.root.openDir(io, scenarios_path, .{ .iterate = true }) catch |err|
        std.process.fatal("cannot open {s}: {t}", .{ scenarios_path, err });
    defer scenarios.close(io);

    var entries = scenarios.iterate();

    while (entries.next(io) catch |err| std.process.fatal("cannot list {s}: {t}", .{ scenarios_path, err })) |entry| {
        if (entry.kind != .directory) continue;

        const session = sessions.path(b, entry.name);
        const run = b.addRunArtifact(limit);

        run.setName(b.fmt("scenario {s}", .{entry.name}));
        run.addArtifactArg2(cli, .{});
        run.addArgs(&.{ "--time", "1700000000000", "--seed", "1", "--script" });
        run.addFileArg2(session.path(b, "script.json"), .{});
        run.setStdIn(.{ .lazy_path = session.path(b, "input.jsonl") });
        run.addCheck(.{ .expect_stdout_snapshot = session.path(b, "output.jsonl") });
        run.expectExitCode(0);

        test_step.dependOn(&run.step);
    }
}

/// Links the modules that must be pure into a WebAssembly module for a
/// target without an operating system, and fails when that module asks its
/// host for anything. Code that constructs input or output, spawns a thread,
/// or prints does not compile for the target; an external function, which
/// does compile, becomes an import and is caught there.
fn addPurityCheck(b: *std.Build, test_step: *std.Build.Step, check_step: *std.Build.Step) void {
    const bare_target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding });

    // An optimizer could drop a call to the host before anyone sees it.
    const optimize: std.lang.Optimize = .debug;
    const bare: Pure = .create(b, bare_target, optimize);

    const linked = b.addExecutable(.{
        .name = "purity",
        .root_module = b.createModule(.{
            .root_source_file = b.path(source.purity),
            .target = bare_target,
            .optimize = optimize,
            .imports = &bare.imports(),
        }),
    });

    // The module has no entry point: its one export keeps the functions of
    // the modules in it.
    linked.entry = .disabled;
    linked.rdynamic = true;

    const imports = b.addExecutable(.{
        .name = "imports",
        .root_module = b.createModule(.{
            .root_source_file = b.path(source.imports),
            .target = b.graph.host,
            .optimize = .debug,
        }),
    });

    const run = b.addRunArtifact(imports);

    run.addArtifactArg2(linked, .{});
    run.expectExitCode(0);

    const imports_tests = b.addTest(.{ .name = "imports", .root_module = imports.root_module });

    test_step.dependOn(&run.step);
    test_step.dependOn(&b.addRunArtifact(imports_tests).step);
    check_step.dependOn(&imports_tests.step);
    check_step.dependOn(&linked.step);
}
