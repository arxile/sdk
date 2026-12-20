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

    const test_step = b.step("test", "Run the tests, the purity check, and the format check");
    const check_step = b.step("check", "Compile everything without running or installing it");

    const Tested = struct { name: []const u8, module: *std.Build.Module };

    const tested = [_]Tested{
        .{ .name = "protocol", .module = native.protocol },
        .{ .name = "effects", .module = native.effects },
        .{ .name = "kernel", .module = native.kernel },
        .{ .name = "extensions", .module = native.extensions },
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
        .paths = b.pathList(&.{ "build.zig", "build.zig.zon", "apps", "share", "src", "tests" }),
        .check = true,
    });

    test_step.dependOn(&format.step);

    addPurityCheck(b, test_step, check_step);
}

/// Links the modules that must be pure into a WebAssembly module for a
/// target without an operating system, and fails when that module asks its
/// host for anything. Code that constructs input or output, spawns a thread,
/// or prints does not compile for the target; an external function, which
/// does compile, becomes an import and is caught there.
fn addPurityCheck(b: *std.Build, test_step: *std.Build.Step, check_step: *std.Build.Step) void {
    const bare_target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding });
    const bare: Pure = .create(b, bare_target, .safe);

    const linked = b.addExecutable(.{
        .name = "purity",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/purity.zig"),
            .target = bare_target,
            .optimize = .safe,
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
            .root_source_file = b.path("tests/imports.zig"),
            .target = b.graph.host,
            .optimize = .debug,
        }),
    });

    const run = b.addRunArtifact(imports);

    run.addArtifactArg(linked);
    run.expectExitCode(0);

    const imports_tests = b.addTest(.{ .name = "imports", .root_module = imports.root_module });

    test_step.dependOn(&run.step);
    test_step.dependOn(&b.addRunArtifact(imports_tests).step);
    check_step.dependOn(&linked.step);
}
