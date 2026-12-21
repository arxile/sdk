// SPDX-License-Identifier: MPL-2.0

//! What the status of an HTTP answer says of a call when its body says
//! nothing that a format reads.

const std = @import("std");
const effects = @import("effects");

/// The kind of the fault behind an answer that is no success.
pub fn category(status: u16) effects.Category {
    return switch (status) {
        // A payment that is due withholds the account as a wrong key does.
        401, 402, 403 => .auth,
        408 => .unavailable,
        429 => .rate_limited,
        400, 404...407, 409...428, 430...499 => .invalid_request,
        500...599 => .unavailable,
        // An answer that is neither a success nor an error is none that a
        // call expects: a redirect, which the transport does not follow.
        else => .invalid_response,
    };
}

const testing = std.testing;

test "a status tells the kind of a fault" {
    const cases = [_]struct { u16, effects.Category }{
        .{ 400, .invalid_request },
        .{ 401, .auth },
        .{ 402, .auth },
        .{ 403, .auth },
        .{ 404, .invalid_request },
        .{ 408, .unavailable },
        .{ 413, .invalid_request },
        .{ 429, .rate_limited },
        .{ 499, .invalid_request },
        .{ 500, .unavailable },
        .{ 529, .unavailable },
        .{ 599, .unavailable },
        .{ 302, .invalid_response },
        .{ 199, .invalid_response },
        .{ 600, .invalid_response },
        .{ 0, .invalid_response },
    };

    for (cases) |case| {
        const status, const expected = case;

        try testing.expectEqual(expected, category(status));
    }
}
