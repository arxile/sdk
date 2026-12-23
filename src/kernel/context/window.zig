// SPDX-License-Identifier: MPL-2.0

//! The window of a history: how many of the nodes a speaker sees enter a
//! request under a budget. The rules are one function of numbers, so that
//! they are tested without a tree.

const std = @import("std");
const effects = @import("effects");
const protocol = @import("protocol");

const Budget = protocol.model.Budget;
const Cost = effects.format.Cost;

/// Goes into the provenance of a generated node. It changes when the rules
/// give another window for the same costs and the same budget.
pub const version: u32 = 2;

/// A share is written in thousandths, because the protocol has no form for
/// a fraction.
const whole: u32 = 1000;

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
    /// What its head and its tail were estimated at.
    head: u64 = 0,
    tail: u64 = 0,
};

/// What the texts of the head or of the tail take together.
pub const Zone = struct {
    tokens: u64 = 0,
    /// Those of them that leave the request at the first cut.
    leaving: u64 = 0,
    exact: bool = true,

    fn lean(whole_zone: Zone) Zone {
        return .{ .tokens = whole_zone.tokens - whole_zone.leaving, .exact = whole_zone.exact };
    }
};

/// What a request holds beside its history.
pub const Beside = struct {
    head: Zone = .{},
    tail: Zone = .{},
    /// The most the format adds to a request beside its turns. Every total
    /// holds it, beside a reported input as well: that input held what its
    /// own request was given, which this one does not carry, so what a
    /// format adds is counted at its most.
    added: Cost = .nothing,

    /// The same without what leaves at the first cut.
    pub fn lean(beside: Beside) Beside {
        return .{ .head = beside.head.lean(), .tail = beside.tail.lean(), .added = beside.added };
    }
};

pub const Window = struct {
    /// The first cost that enters, or their number when there is none.
    start: usize,
    /// What leaves at the first cut is in the request no more.
    lean: bool = false,
    total: u64,
    /// The total holds an estimate, and the limit is lower by the margin.
    estimated: bool,
    /// The most the total may be.
    limit: u64,

    /// Whether the last node with all that stands beside the history, or
    /// that alone where no node enters, is more than the limit.
    pub fn overflows(window: Window) bool {
        return window.total > window.limit;
    }
};

/// `costs` run from where the window began last time to the head, and hold
/// only the nodes the speaker sees. `margin` is in thousandths.
pub fn assemble(costs: []const Cost, earlier: ?Earlier, budget: Budget, margin: u32, beside: Beside) Window {
    std.debug.assert(valid(budget));

    const rest: u64 = budget.window - budget.reserve;
    const held: u64 = rest * @min(margin, whole) / whole;

    const before: Earlier = earlier orelse .{ .at = 0, .reported = 0 };

    // A reported input held the head and the tail of its request. What
    // they lost since is not taken off: estimates lean high, and a
    // difference of two would lean low. A provider may report any number,
    // so the sum stops at the top.
    const grew = .{ beside.head.tokens -| before.head, beside.tail.tokens -| before.tail };

    var total: u64 = before.reported +| grew[0] +| grew[1] +| beside.added.tokens;
    var estimated = !beside.added.exact or (grew[0] != 0 and !beside.head.exact) or (grew[1] != 0 and !beside.tail.exact);

    for (costs[before.at..]) |cost| {
        total +|= cost.tokens;
        estimated = estimated or !cost.exact;
    }

    const limit: u64 = rest - if (estimated) held else 0;

    if (total <= limit) return .{ .start = 0, .lean = false, .total = total, .estimated = estimated, .limit = limit };

    return cut(costs, budget, held, beside.lean());
}

/// The window of a request that did not fit, where `beside` is what stays
/// around it: the history is cut to its share of what that leaves. After it
/// the total is a sum of the costs again.
fn cut(costs: []const Cost, budget: Budget, held: u64, beside: Beside) Window {
    const rest: u64 = budget.window - budget.reserve;
    const head = beside.head;
    const tail = beside.tail;
    const around: u64 = head.tokens +| tail.tokens;
    const kept: u64 = (rest -| around) * budget.keep / whole;

    // What the format adds counts against the share of the history.
    var history: u64 = beside.added.tokens;
    var estimated = !beside.added.exact or (head.tokens != 0 and !head.exact) or (tail.tokens != 0 and !tail.exact);

    var window: Window = .{
        .start = 0,
        .lean = true,
        .total = around +| history,
        .estimated = estimated,
        .limit = rest - if (estimated) held else 0,
    };

    // From the last node toward the root. The last stays whatever it costs,
    // and the first stays out unless it is the last, because the start
    // moves forward. The sum grows and the limit does not, so the walk ends
    // at the first node that does not fit.
    for (0..costs.len) |passed| {
        const at = costs.len - 1 - passed;

        if (at == 0 and passed != 0) break;

        history += costs[at].tokens;
        estimated = estimated or !costs[at].exact;

        const total = around +| history;
        const limit: u64 = rest - if (estimated) held else 0;

        if (passed != 0 and (history > kept or total > limit)) break;

        window = .{ .start = at, .lean = true, .total = total, .estimated = estimated, .limit = limit };
    }

    return window;
}

const testing = std.testing;

/// A rest of a hundred tokens, half of it kept, and a tenth held back.
const hundred: Budget = .{ .window = 110, .reserve = 10 };
const tenth: u32 = 100;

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
    const window = assemble(&estimates(&.{ 30, 30, 30 }), null, hundred, tenth, .{});

    try testing.expectEqual(Window{ .start = 0, .total = 90, .estimated = true, .limit = 90 }, window);
}

test "a total above the limit is cut down to the kept share" {
    const window = assemble(&estimates(&.{ 40, 20, 20, 11 }), null, hundred, tenth, .{});

    try testing.expectEqual(Window{ .start = 2, .lean = true, .total = 31, .estimated = true, .limit = 90 }, window);
}

test "the last node stays when it is more than the kept share" {
    const window = assemble(&estimates(&.{ 50, 60 }), null, hundred, tenth, .{});

    try testing.expectEqual(Window{ .start = 1, .lean = true, .total = 60, .estimated = true, .limit = 90 }, window);
}

test "a last node above the limit overflows" {
    const window = assemble(&estimates(&.{ 10, 91 }), null, hundred, tenth, .{});

    try testing.expect(window.overflows());
    try testing.expectEqual(1, window.start);

    // Alone on its path it overflows as well.
    try testing.expect(assemble(&estimates(&.{91}), null, hundred, tenth, .{}).overflows());
    try testing.expect(!assemble(&estimates(&.{90}), null, hundred, tenth, .{}).overflows());
}

test "exact costs take no margin" {
    const costs = [_]Cost{ .{ .tokens = 50, .exact = true }, .{ .tokens = 50, .exact = true } };
    const window = assemble(&costs, null, hundred, tenth, .{});

    try testing.expectEqual(Window{ .start = 0, .total = 100, .estimated = false, .limit = 100 }, window);
}

test "a cut that keeps the whole share still ends within the limit" {
    const all: Budget = .{ .window = 110, .reserve = 10, .keep = 1000 };
    const window = assemble(&estimates(&.{ 30, 30, 30, 30 }), null, all, tenth, .{});

    try testing.expectEqual(Window{ .start = 1, .lean = true, .total = 90, .estimated = true, .limit = 90 }, window);
}

test "a reported input stands for the costs before its node" {
    const costs = estimates(&.{ 30, 30, 30, 10 });

    // The sum of the costs is a hundred, and the provider took twenty for
    // the first two.
    const within = assemble(&costs, .{ .at = 2, .reported = 20 }, hundred, tenth, .{});

    try testing.expectEqual(Window{ .start = 0, .total = 60, .estimated = true, .limit = 90 }, within);

    // After a cut the total is a sum of the costs again.
    const above = assemble(&costs, .{ .at = 2, .reported = 70 }, hundred, tenth, .{});

    try testing.expectEqual(Window{ .start = 2, .lean = true, .total = 40, .estimated = true, .limit = 90 }, above);

    const huge = assemble(&costs, .{ .at = 2, .reported = std.math.maxInt(u64) }, hundred, tenth, .{});

    try testing.expectEqual(2, huge.start);
}

test "a reported input is exact and takes no margin" {
    const costs = [_]Cost{ .{ .tokens = 50, .exact = true }, .{ .tokens = 30, .exact = true } };
    const window = assemble(&costs, .{ .at = 1, .reported = 65 }, hundred, tenth, .{});

    try testing.expectEqual(Window{ .start = 0, .total = 95, .estimated = false, .limit = 100 }, window);
}

test "a cut moves the start forward even when the costs would fit" {
    // The provider took far more than the estimates say, so the sum of
    // all the costs is within the kept share and the total is not.
    const window = assemble(&estimates(&.{ 10, 10 }), .{ .at = 1, .reported = 85 }, hundred, tenth, .{});

    try testing.expectEqual(Window{ .start = 1, .lean = true, .total = 10, .estimated = true, .limit = 90 }, window);
}

test "a path of which the speaker sees nothing gives an empty window" {
    const window = assemble(&.{}, null, hundred, tenth, .{});

    try testing.expectEqual(Window{ .start = 0, .total = 0, .estimated = false, .limit = 100 }, window);
}

/// A format that adds something to a request, estimated at ten tokens.
const ten: Beside = .{ .added = .{ .tokens = 10, .exact = false } };

test "a request costs what its format adds beside its turns" {
    const within = assemble(&estimates(&.{ 30, 30, 20 }), null, hundred, tenth, ten);

    try testing.expectEqual(Window{ .start = 0, .total = 90, .estimated = true, .limit = 90 }, within);

    // A token more is cut down to the kept share, which holds what the
    // format adds as well.
    const above = assemble(&estimates(&.{ 30, 30, 21 }), null, hundred, tenth, ten);

    try testing.expectEqual(Window{ .start = 2, .lean = true, .total = 31, .estimated = true, .limit = 90 }, above);
}

test "what a format adds as an estimate takes the margin from exact costs, and an exact count of it takes none" {
    const costs = [_]Cost{ .{ .tokens = 50, .exact = true }, .{ .tokens = 30, .exact = true } };

    const estimated = assemble(&costs, null, hundred, tenth, ten);

    try testing.expectEqual(Window{ .start = 0, .total = 90, .estimated = true, .limit = 90 }, estimated);

    const exact = assemble(&costs, null, hundred, tenth, .{ .added = .{ .tokens = 20, .exact = true } });

    try testing.expectEqual(Window{ .start = 0, .total = 100, .estimated = false, .limit = 100 }, exact);
}

test "what a format adds is counted beside a reported input" {
    const costs = estimates(&.{ 30, 30, 30, 10 });
    const window = assemble(&costs, .{ .at = 2, .reported = 20 }, hundred, tenth, ten);

    try testing.expectEqual(Window{ .start = 0, .total = 70, .estimated = true, .limit = 90 }, window);

    const huge = assemble(&costs, .{ .at = 2, .reported = std.math.maxInt(u64) }, hundred, tenth, ten);

    try testing.expectEqual(2, huge.start);
}

test "a last node fits only with what the format adds to its request" {
    try testing.expect(!assemble(&estimates(&.{80}), null, hundred, tenth, ten).overflows());
    try testing.expect(assemble(&estimates(&.{81}), null, hundred, tenth, ten).overflows());

    const after = assemble(&estimates(&.{ 10, 81 }), null, hundred, tenth, ten);

    try testing.expectEqual(Window{ .start = 1, .lean = true, .total = 91, .estimated = true, .limit = 90 }, after);

    // An exact node keeps the margin when what the format adds is an
    // estimate, so ninety-five tokens are too many where a hundred fit.
    const exact = [_]Cost{ .{ .tokens = 50, .exact = true }, .{ .tokens = 85, .exact = true } };
    const held = assemble(&exact, null, hundred, tenth, ten);

    try testing.expectEqual(Window{ .start = 1, .lean = true, .total = 95, .estimated = true, .limit = 90 }, held);
}

test "a window of no node costs what the format adds, and overflows when that alone does not fit" {
    const window = assemble(&.{}, null, hundred, tenth, ten);

    try testing.expectEqual(Window{ .start = 0, .total = 10, .estimated = true, .limit = 90 }, window);

    const tiny: Budget = .{ .window = 20, .reserve = 10 };
    const over = assemble(&.{}, null, tiny, tenth, ten);

    try testing.expectEqual(Window{ .start = 0, .lean = true, .total = 10, .estimated = true, .limit = 9 }, over);
}

fn zone(tokens: u64, leaving: u64) Zone {
    return .{ .tokens = tokens, .leaving = leaving, .exact = false };
}

test "the head and the tail are taken first, and a cut keeps a share of what they leave" {
    const beside: Beside = .{ .head = zone(30, 0), .tail = zone(10, 0) };

    // Fifty of the ninety are left for the history.
    const within = assemble(&estimates(&.{ 20, 20, 10 }), null, hundred, tenth, beside);

    try testing.expectEqual(Window{ .start = 0, .total = 90, .estimated = true, .limit = 90 }, within);

    // A token more is cut to half of the sixty that the two leave of the
    // hundred.
    const above = assemble(&estimates(&.{ 11, 10, 10, 20 }), null, hundred, tenth, beside);

    try testing.expectEqual(Window{ .start = 2, .lean = true, .total = 70, .estimated = true, .limit = 90 }, above);

    // What the format adds is of the history's share.
    const added = assemble(&estimates(&.{ 11, 10, 10, 20 }), null, hundred, tenth, .{ .head = beside.head, .tail = beside.tail, .added = ten.added });

    try testing.expectEqual(Window{ .start = 3, .lean = true, .total = 70, .estimated = true, .limit = 90 }, added);

    // Two that leave the history nothing leave the last node.
    const crowded = assemble(&estimates(&.{ 1, 1 }), null, hundred, tenth, .{ .head = zone(90, 0), .tail = zone(40, 0) });

    try testing.expectEqual(Window{ .start = 1, .lean = true, .total = 131, .estimated = true, .limit = 90 }, crowded);
}

test "a head that is an estimate takes the margin, and one that is exact or of nothing takes none" {
    const costs = [_]Cost{.{ .tokens = 50, .exact = true }};

    for ([_]struct { Zone, bool }{ .{ zone(10, 0), true }, .{ zone(0, 0), false }, .{ .{ .tokens = 10 }, false } }) |case| {
        const head, const estimated = case;

        try testing.expectEqual(estimated, assemble(&costs, null, hundred, tenth, .{ .head = head }).estimated);
        try testing.expectEqual(estimated, assemble(&costs, null, hundred, tenth, .{ .tail = head }).estimated);
    }
}

test "beside a reported input the head and the tail count by what they grew, each by itself" {
    const costs = estimates(&.{ 30, 10 });

    const cases = [_]struct { Zone, Zone, u64 }{
        // As they were.
        .{ zone(20, 0), zone(10, 0), 50 },
        // What one lost does not pay for what the other gained.
        .{ zone(25, 0), zone(4, 0), 55 },
        .{ zone(5, 0), zone(17, 0), 57 },
        .{ zone(0, 0), zone(0, 0), 50 },
    };

    for (cases) |case| {
        const head, const tail, const total = case;
        const window = assemble(&costs, .{ .at = 1, .reported = 40, .head = 20, .tail = 10 }, hundred, tenth, .{ .head = head, .tail = tail });

        try testing.expectEqual(Window{ .start = 0, .total = total, .estimated = true, .limit = 90 }, window);
    }

    // A request that told of neither had neither.
    const first = assemble(&costs, .{ .at = 1, .reported = 40 }, hundred, tenth, .{ .head = zone(20, 0) });

    try testing.expectEqual(70, first.total);

    // Two that did not grow leave a reported input as exact as it was.
    const same = assemble(&.{.{ .tokens = 0, .exact = true }}, .{ .at = 0, .reported = 95, .head = 20 }, hundred, tenth, .{ .head = zone(20, 0) });

    try testing.expectEqual(Window{ .start = 0, .total = 95, .estimated = false, .limit = 100 }, same);
}

test "what may leave does so at the first cut and not before, whatever the history holds" {
    const beside: Beside = .{ .head = zone(40, 30), .tail = zone(10, 5) };

    // All of it is in while all fits.
    const whole_one = assemble(&estimates(&.{ 20, 20 }), null, hundred, tenth, beside);

    try testing.expectEqual(Window{ .start = 0, .total = 90, .estimated = true, .limit = 90 }, whole_one);

    // At the cut the history has half of the eighty-five that are left.
    const after = assemble(&estimates(&.{ 20, 11, 20, 11 }), null, hundred, tenth, beside);

    try testing.expectEqual(Window{ .start = 1, .lean = true, .total = 57, .estimated = true, .limit = 90 }, after);

    // One node alone, and none at all, have nothing else to give.
    const alone = assemble(&estimates(&.{60}), null, hundred, tenth, beside);

    try testing.expectEqual(Window{ .start = 0, .lean = true, .total = 75, .estimated = true, .limit = 90 }, alone);

    const none = assemble(&.{}, null, hundred, tenth, .{ .head = zone(95, 80) });

    try testing.expectEqual(Window{ .start = 0, .lean = true, .total = 15, .estimated = true, .limit = 90 }, none);
}

test "a head of any size overflows and nothing else" {
    const top: Zone = zone(std.math.maxInt(u64), 0);
    const window = assemble(&estimates(&.{ 10, 10 }), .{ .at = 1, .reported = 5 }, hundred, tenth, .{ .head = top, .tail = top, .added = ten.added });

    try testing.expect(window.overflows());
    try testing.expectEqual(1, window.start);
}
