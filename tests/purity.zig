// SPDX-License-Identifier: MPL-2.0

//! The check that the kernel and the extensions perform no input or output.
//! It is linked for a target without an operating system and keeps every
//! public function of the modules, so that each is compiled there and what
//! it refers to must resolve. At compile time it rejects a signature or a
//! public type that mentions a `std.Io`.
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

/// How deep the walk follows nested namespaces and the types inside a signature.
const max_depth = 8;

const eval_branch_quota = 1_000_000;

comptime {
    @setEvalBranchQuota(eval_branch_quota);

    for (@typeInfo(@TypeOf(modules)).@"struct".field_names) |name| {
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
        .@"struct" => |info| info.decl_names,
        .@"enum" => |info| info.decl_names,
        .@"union" => |info| info.decl_names,
        .@"opaque" => |info| info.decl_names,
        else => null,
    };
}

/// A namespace that names one above it, as `@This()` does, is not entered
/// again.
fn entered(comptime Namespace: type, comptime ancestors: []const type) bool {
    return ancestors.len == max_depth or std.mem.findScalar(type, ancestors, Namespace) != null;
}

/// `path` names the namespace from its module down, for the error message.
fn walk(comptime path: []const u8, comptime Namespace: type, comptime ancestors: []const type) void {
    if (entered(Namespace, ancestors)) return;

    const names = declNames(Namespace) orelse return;

    for (names) |name| {
        const Value = @TypeOf(@field(Namespace, name));
        const here = path ++ "." ++ name;

        if (Value == type) {
            const Declared = @field(Namespace, name);

            if (mentionsIo(Declared, 0)) @compileError("`" ++ here ++ "` holds a `std.Io`");

            walk(here, Declared, ancestors ++ .{Namespace});
        } else if (@typeInfo(Value) == .@"fn") {
            // An `Io` handed in compiles for any target, so the signature
            // is what keeps it out.
            if (mentionsIo(Value, 0)) @compileError("`" ++ here ++ "` takes or returns a `std.Io`");
        }
    }
}

fn keep(comptime Namespace: type, comptime ancestors: []const type) void {
    if (comptime entered(Namespace, ancestors)) return;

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

fn mentionsIo(comptime T: type, comptime depth: usize) bool {
    if (T == std.Io) return true;

    // The interfaces of a reader and a writer perform nothing by
    // themselves, although the types their functions name reach an `Io`.
    if (T == std.Io.Writer or T == std.Io.Reader) return false;
    if (depth == max_depth) return false;

    const children: []const type = switch (@typeInfo(T)) {
        .pointer => |info| &.{info.child},
        .optional => |info| &.{info.child},
        .array => |info| &.{info.child},
        .error_union => |info| &.{info.payload},
        .@"struct" => |info| info.field_types,
        .@"union" => |info| info.field_types,
        .@"fn" => |info| {
            for (info.param_types) |param_type| {
                const Param = param_type orelse continue;

                if (mentionsIo(Param, depth + 1)) return true;
            }

            const Return = info.return_type orelse return false;

            return mentionsIo(Return, depth + 1);
        },
        else => return false,
    };

    for (children) |Child| {
        if (mentionsIo(Child, depth + 1)) return true;
    }

    return false;
}
