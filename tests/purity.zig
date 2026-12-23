// SPDX-License-Identifier: MPL-2.0

//! The check that the kernel and the extensions perform no input or output.
//! It is linked for a target without an operating system and keeps every
//! public function of the modules, so that each is compiled there and what
//! it refers to must resolve. At compile time it rejects a signature, a
//! variable, or a public type that mentions a `std.Io`.
//!
//! Two things are out of its reach. A generic function is compiled only
//! where the modules themselves instantiate it. And code under a condition
//! on the target is not compiled for this one at all, so a pure module
//! takes no such condition.
//!
//! The walk cannot tell a module's own type from a public alias of a type
//! of the standard library, so it follows both. A pure module therefore
//! aliases publicly only what builds without an operating system.

const std = @import("std");

const modules = .{
    .protocol = @import("protocol"),
    .effects = @import("effects"),
    .kernel = @import("kernel"),
    .extensions = @import("extensions"),
};

/// How deep the walk follows nested namespaces.
const max_depth: usize = 8;

const eval_branch_quota: u32 = 1_000_000;

comptime {
    @setEvalBranchQuota(eval_branch_quota);

    // The build says which modules there are, and an import takes a literal.
    for (@import("build").modules) |name| {
        if (!@hasField(@TypeOf(modules), name)) @compileError("nothing looks for input and output in the module `" ++ name ++ "`");

        walk(name, @field(modules, name), &.{});
    }
}

/// Keeps every public function of the modules in the linked module. It is
/// never called.
export fn roots() void {
    @setEvalBranchQuota(eval_branch_quota);

    inline for (@typeInfo(@TypeOf(modules)).@"struct".field_names) |name| {
        keep(@field(modules, name), &.{});
    }
}

fn declNames(comptime Namespace: type) ?[]const [:0]const u8 {
    return switch (@typeInfo(Namespace)) {
        .@"struct", .@"enum", .@"union", .@"opaque" => std.meta.declarations(Namespace),
        else => null,
    };
}

/// A namespace that names one above it, as `@This()` does, is not entered
/// again.
fn entered(comptime Namespace: type, comptime ancestors: []const type) bool {
    return std.mem.findScalar(type, ancestors, Namespace) != null;
}

/// `path` names the namespace from its module down, for the error message.
fn walk(comptime path: []const u8, comptime Namespace: type, comptime ancestors: []const type) void {
    if (entered(Namespace, ancestors)) return;

    const names = declNames(Namespace) orelse return;

    if (ancestors.len == max_depth) @compileError("`" ++ path ++ "` lies deeper than the walk goes");

    for (names) |name| {
        const Value = @TypeOf(@field(Namespace, name));
        const here = path ++ "." ++ name;

        if (Value == type) {
            const Declared = @field(Namespace, name);

            if (mentionsIo(Declared, &.{})) @compileError("`" ++ here ++ "` holds a `std.Io`");

            walk(here, Declared, ancestors ++ .{Namespace});
        } else if (mentionsIo(Value, &.{})) {
            // An `Io` handed in compiles for any target, so the signature
            // of a function and the type of a variable are what keep it out.
            @compileError("`" ++ here ++ "` takes, returns, or holds a `std.Io`");
        }
    }
}

fn keep(comptime Namespace: type, comptime ancestors: []const type) void {
    // Where this stops, the walk has failed.
    if (comptime ancestors.len == max_depth or entered(Namespace, ancestors)) return;

    const names = comptime declNames(Namespace) orelse &.{};

    inline for (names) |name| {
        const Value = @TypeOf(@field(Namespace, name));

        if (Value == type) {
            keep(@field(Namespace, name), ancestors ++ .{Namespace});
        } else if (@typeInfo(Value) == .@"fn" and !@typeInfo(Value).@"fn".is_generic) {
            std.mem.doNotOptimizeAway(&@field(Namespace, name));
        }
    }
}

/// `within` are the types that `T` lies in, one of which it may name again.
fn mentionsIo(comptime T: type, comptime within: []const type) bool {
    if (T == std.Io) return true;

    // The interfaces of a reader and a writer perform nothing by
    // themselves, although the types their functions name reach an `Io`.
    if (T == std.Io.Writer or T == std.Io.Reader or entered(T, within)) return false;

    const children: []const type = switch (@typeInfo(T)) {
        inline .array, .optional, .pointer => |info| &.{info.child},
        .error_union => |info| &.{info.payload},
        inline .@"struct", .@"union" => |info| info.field_types,
        .@"fn" => |info| {
            for (info.param_types) |param_type| {
                const Param = param_type orelse continue;

                if (mentionsIo(Param, within ++ .{T})) return true;
            }

            const Return = info.return_type orelse return false;

            return mentionsIo(Return, within ++ .{T});
        },
        else => return false,
    };

    for (children) |Child| {
        if (mentionsIo(Child, within ++ .{T})) return true;
    }

    return false;
}
