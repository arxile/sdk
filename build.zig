// SPDX-License-Identifier: MPL-2.0

const std = @import("std");

/// The modules that perform no input or output, built for one target.
const Pure = struct {
    protocol: *std.Build.Module,
    effects: *std.Build.Module,
    kernel: *std.Build.Module,
    extensions: *std.Build.Module,

    fn create(
        b: *std.Build,
        target: std.Build.ResolvedTarget,
        optimize: std.builtin.Optimize,
    ) Pure {
        const protocol = b.createModule(.{
            .root_source_file = b.path("share/protocol/root.zig"),
            .target = target,
            .optimize = optimize,
        });

        const effects = b.createModule(.{
            .root_source_file = b.path("share/effects/root.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "protocol", .module = protocol },
            },
        });

        const kernel = b.createModule(.{
            .root_source_file = b.path("src/kernel/root.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "protocol", .module = protocol },
                .{ .name = "effects", .module = effects },
            },
        });

        const extensions = b.createModule(.{
            .root_source_file = b.path("src/extensions/root.zig"),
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

    // What ships keeps its safety checks, so the default is not a debug build.
    const optimize = b.option(
        std.builtin.Optimize,
        "optimize",
        "Prioritize performance, safety, or binary size (default: safe)",
    ) orelse .safe;

    const native: Pure = .create(b, target, optimize);

    const runtime = b.createModule(.{
        .root_source_file = b.path("src/runtime/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &native.imports(),
    });

    const cli = b.addExecutable(.{
        .name = "arxile",
        .root_module = b.createModule(.{
            .root_source_file = b.path("apps/cli/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "protocol", .module = native.protocol },
                .{ .name = "runtime", .module = runtime },
            },
        }),
    });

    b.installArtifact(cli);

    const test_step = b.step("test", "Run the tests and the purity check");

    const tested = [_]*std.Build.Module{
        native.protocol,
        native.effects,
        native.kernel,
        native.extensions,
        runtime,
        cli.root_module,
    };

    for (tested) |module| {
        const run = b.addRunArtifact(b.addTest(.{ .root_module = module }));

        test_step.dependOn(&run.step);
    }

    // A target without an operating system: code that constructs input or
    // output, spawns a thread, or prints does not compile for it.
    const bare_target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding });

    const bare: Pure = .create(b, bare_target, .safe);

    const purity = b.addObject(.{
        .name = "purity",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/purity.zig"),
            .target = bare_target,
            .optimize = .safe,
            .imports = &bare.imports(),
        }),
    });

    test_step.dependOn(&purity.step);
}
