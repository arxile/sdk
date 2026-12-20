// SPDX-License-Identifier: MPL-2.0

//! The check that the kernel and the extensions perform no input or output.
//! It is compiled for a target without an operating system and references
//! every public declaration, so that the compiler analyzes each of them
//! there. A generic function is analyzed only where the modules themselves
//! instantiate it.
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

/// `path` names the namespace from its module down, for the error message.
/// `ancestors` are the namespaces being walked above this one; a namespace
/// that names one of them, as `@This()` does, is not entered again.
fn walk(comptime path: []const u8, comptime Namespace: type, comptime ancestors: []const type) void {
    if (ancestors.len == max_depth) return;
    if (std.mem.indexOfScalar(type, ancestors, Namespace) != null) return;

    const names = switch (@typeInfo(Namespace)) {
        .@"struct" => |info| info.decl_names,
        .@"enum" => |info| info.decl_names,
        .@"union" => |info| info.decl_names,
        .@"opaque" => |info| info.decl_names,
        else => return,
    };

    for (names) |name| {
        const value = &@field(Namespace, name);
        const Value = @TypeOf(value.*);

        if (Value == type) {
            walk(path ++ "." ++ name, value.*, ancestors ++ .{Namespace});
        } else if (@typeInfo(Value) == .@"fn") {
            rejectIo(path ++ "." ++ name, Value);
        }
    }
}

/// An `Io` handed in compiles for any target, so the signature is what
/// keeps it out.
fn rejectIo(comptime path: []const u8, comptime Fn: type) void {
    const info = @typeInfo(Fn).@"fn";
    const message = "`" ++ path ++ "` takes or returns a `std.Io`";

    for (info.param_types) |param_type| {
        const Param = param_type orelse continue;

        if (mentionsIo(Param, 0)) @compileError(message);
    }

    const Return = info.return_type orelse return;

    if (mentionsIo(Return, 0)) @compileError(message);
}

fn mentionsIo(comptime T: type, comptime depth: usize) bool {
    if (T == std.Io) return true;
    if (depth == max_depth) return false;

    const children: []const type = switch (@typeInfo(T)) {
        .pointer => |info| &.{info.child},
        .optional => |info| &.{info.child},
        .array => |info| &.{info.child},
        .error_union => |info| &.{info.payload},
        .@"struct" => |info| info.field_types,
        .@"union" => |info| info.field_types,
        else => return false,
    };

    for (children) |Child| {
        if (mentionsIo(Child, depth + 1)) return true;
    }

    return false;
}
