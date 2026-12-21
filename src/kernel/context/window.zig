// SPDX-License-Identifier: MPL-2.0

//! The window of a history: how many of the nodes a speaker sees enter a
//! request under a budget. The rules are one function of numbers, so that
//! they are tested without a tree.

const std = @import("std");
const protocol = @import("protocol");
const effects = @import("effects");

const Budget = protocol.model.Budget;
const Cost = effects.format.Cost;

/// Goes into the provenance of a generated node. It changes when the rules
/// give another window for the same path.
pub const version: u32 = 1;

/// A share is written in thousandths, because the protocol has no form for
/// a fraction.
const whole = 1000;

/// A budget reserves room for a reply, leaves room for a history, and
/// keeps a share of it. A reserve of nothing would ask a provider for a
/// reply of no token, which none gives.
pub fn valid(budget: Budget) bool {
    return budget.reserve != 0 and budget.reserve < budget.window and budget.keep != 0 and budget.keep <= whole;
}

/// The request before this one by the same speaker, whose window began
/// where the costs begin.
pub const Earlier = struct {
    /// Where the node it generated lies among the costs.
    at: usize,
    /// The input its provider reported: everything before that node.
    reported: u64,
};

pub const Window = struct {
    /// The first cost that enters, or their number when there is none.
    start: usize,
    total: u64,
    /// The total holds an estimate, and the limit is lower by the margin.
    estimated: bool,
    /// The most the total may be.
    limit: u64,
    /// The last node alone is more than the limit.
    overflows: bool,
};

/// `costs` run from where the window began last time to the head, and hold
/// only the nodes the speaker sees. `margin` is in thousandths.
pub fn assemble(costs: []const Cost, earlier: ?Earlier, budget: Budget, margin: u32) Window {
    std.debug.assert(valid(budget));

    const rest: u64 = budget.window - budget.reserve;
    const kept = rest * budget.keep / whole;
    const held = rest * @min(margin, whole) / whole;

    const counted = if (earlier) |request| request.at else 0;

    // A provider may report any number, so the sum stops at the top.
    var total: u64 = if (earlier) |request| request.reported else 0;
    var estimated = false;

    for (costs[counted..]) |cost| {
        total +|= cost.tokens;
        estimated = estimated or !cost.exact;
    }

    var limit = rest - if (estimated) held else 0;

    if (total <= limit) return .{
        .start = 0,
        .total = total,
        .estimated = estimated,
        .limit = limit,
        .overflows = false,
    };

    // A total above the limit comes from a cost, so there is a last node,
    // and it stays whatever it costs.
    const last = costs.len - 1;

    total = costs[last].tokens;
    estimated = !costs[last].exact;
    limit = rest - if (estimated) held else 0;

    var window: Window = .{
        .start = last,
        .total = total,
        .estimated = estimated,
        .limit = limit,
        .overflows = total > limit,
    };

    // The start moves forward, so the first cost stays out. The sum grows
    // toward the root and the limit does not, so the walk ends at the first
    // node that does not fit.
    var at = last;

    while (at > 1) {
        at -= 1;
        total += costs[at].tokens;
        estimated = estimated or !costs[at].exact;
        limit = rest - if (estimated) held else 0;

        if (total > @min(kept, limit)) break;

        window = .{ .start = at, .total = total, .estimated = estimated, .limit = limit, .overflows = false };
    }

    return window;
}

const testing = std.testing;

/// A rest of a hundred tokens, half of it kept, and a tenth held back.
const hundred: Budget = .{ .window = 110, .reserve = 10 };
const tenth = 100;

fn estimates(comptime tokens: []const u32) [tokens.len]Cost {
    var costs: [tokens.len]Cost = undefined;

    for (tokens, &costs) |count, *cost| cost.* = .{ .tokens = count, .exact = false };

    return costs;
}

test "a budget leaves room for a history and keeps a share of it" {
    try testing.expect(valid(hundred));
    try testing.expect(valid(.{ .window = 2, .reserve = 1, .keep = 1000 }));
    try testing.expect(!valid(.{ .window = 0, .reserve = 0 }));
    try testing.expect(!valid(.{ .window = 8, .reserve = 8 }));
    try testing.expect(!valid(.{ .window = 8, .reserve = 9 }));
    try testing.expect(!valid(.{ .window = 8, .reserve = 0 }));
    try testing.expect(!valid(.{ .window = 8, .reserve = 1, .keep = 0 }));
    try testing.expect(!valid(.{ .window = 8, .reserve = 1, .keep = 1001 }));
}

test "a total at the limit enters whole" {
    const window = assemble(&estimates(&.{ 30, 30, 30 }), null, hundred, tenth);

    try testing.expectEqual(Window{ .start = 0, .total = 90, .estimated = true, .limit = 90, .overflows = false }, window);
}

test "a total above the limit is cut down to the kept share" {
    const window = assemble(&estimates(&.{ 40, 20, 20, 11 }), null, hundred, tenth);

    try testing.expectEqual(Window{ .start = 2, .total = 31, .estimated = true, .limit = 90, .overflows = false }, window);
}

test "the last node stays when it is more than the kept share" {
    const window = assemble(&estimates(&.{ 50, 60 }), null, hundred, tenth);

    try testing.expectEqual(Window{ .start = 1, .total = 60, .estimated = true, .limit = 90, .overflows = false }, window);
}

test "a last node above the limit overflows" {
    const window = assemble(&estimates(&.{ 10, 91 }), null, hundred, tenth);

    try testing.expect(window.overflows);
    try testing.expectEqual(@as(usize, 1), window.start);

    // Alone on its path it overflows as well.
    try testing.expect(assemble(&estimates(&.{91}), null, hundred, tenth).overflows);
    try testing.expect(!assemble(&estimates(&.{90}), null, hundred, tenth).overflows);
}

test "exact costs take no margin" {
    const costs = [_]Cost{ .{ .tokens = 50, .exact = true }, .{ .tokens = 50, .exact = true } };
    const window = assemble(&costs, null, hundred, tenth);

    try testing.expectEqual(Window{ .start = 0, .total = 100, .estimated = false, .limit = 100, .overflows = false }, window);
}

test "a cut that keeps the whole share still ends within the limit" {
    const all: Budget = .{ .window = 110, .reserve = 10, .keep = 1000 };
    const window = assemble(&estimates(&.{ 30, 30, 30, 30 }), null, all, tenth);

    try testing.expectEqual(Window{ .start = 1, .total = 90, .estimated = true, .limit = 90, .overflows = false }, window);
}

test "a reported input stands for the costs before its node" {
    const costs = estimates(&.{ 30, 30, 30, 10 });

    // The sum of the costs is a hundred, and the provider took twenty for
    // the first two.
    const within = assemble(&costs, .{ .at = 2, .reported = 20 }, hundred, tenth);

    try testing.expectEqual(Window{ .start = 0, .total = 60, .estimated = true, .limit = 90, .overflows = false }, within);

    // After a cut the total is a sum of the costs again.
    const above = assemble(&costs, .{ .at = 2, .reported = 70 }, hundred, tenth);

    try testing.expectEqual(Window{ .start = 2, .total = 40, .estimated = true, .limit = 90, .overflows = false }, above);

    const huge = assemble(&costs, .{ .at = 2, .reported = std.math.maxInt(u64) }, hundred, tenth);

    try testing.expectEqual(@as(usize, 2), huge.start);
}

test "a reported input is exact and takes no margin" {
    const costs = [_]Cost{ .{ .tokens = 50, .exact = true }, .{ .tokens = 30, .exact = true } };
    const window = assemble(&costs, .{ .at = 1, .reported = 65 }, hundred, tenth);

    try testing.expectEqual(Window{ .start = 0, .total = 95, .estimated = false, .limit = 100, .overflows = false }, window);
}

test "a cut moves the start forward even when the costs would fit" {
    // The provider took far more than the estimates say, so the sum of
    // all the costs is within the kept share and the total is not.
    const window = assemble(&estimates(&.{ 10, 10 }), .{ .at = 1, .reported = 85 }, hundred, tenth);

    try testing.expectEqual(Window{ .start = 1, .total = 10, .estimated = true, .limit = 90, .overflows = false }, window);
}

test "a path of which the speaker sees nothing gives an empty window" {
    const window = assemble(&.{}, null, hundred, tenth);

    try testing.expectEqual(Window{ .start = 0, .total = 0, .estimated = false, .limit = 100, .overflows = false }, window);
}
