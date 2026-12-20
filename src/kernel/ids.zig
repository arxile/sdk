// SPDX-License-Identifier: MPL-2.0

//! The source of ids. The kernel has neither a clock nor random numbers of
//! its own, so an id is made from the time and the entropy of the input.

const std = @import("std");

pub const entropy_len = std.Random.DefaultCsprng.secret_seed_length;

pub const Source = struct {
    /// Milliseconds since the Unix epoch.
    now: i64,
    random: std.Random.DefaultCsprng,

    pub fn init(now: i64, entropy: [entropy_len]u8) Source {
        return .{ .now = now, .random = .init(entropy) };
    }

    /// A UUID of version 7 (RFC 9562, section 5.7): 48 bits of the time in
    /// milliseconds, then random bits under the version and the variant.
    pub fn next(source: *Source, comptime Id: type) Id {
        var bytes: [16]u8 = undefined;

        source.random.fill(&bytes);

        const millis: u48 = @intCast(std.math.clamp(source.now, 0, std.math.maxInt(u48)));

        std.mem.writeInt(u48, bytes[0..6], millis, .big);

        bytes[6] = bytes[6] & 0x0f | 0x70;
        bytes[8] = bytes[8] & 0x3f | 0x80;

        return .{ .bytes = bytes };
    }
};

const testing = std.testing;
const NodeId = @import("protocol").id.NodeId;

test "an id carries the time, the version, and the variant" {
    var source: Source = .init(0x0193_a5c0_7e11, @splat(7));

    const id = source.next(NodeId);

    try testing.expectEqualSlices(u8, &.{ 0x01, 0x93, 0xa5, 0xc0, 0x7e, 0x11 }, id.bytes[0..6]);
    try testing.expectEqual(@as(u8, 0x70), id.bytes[6] & 0xf0);
    try testing.expectEqual(@as(u8, 0x80), id.bytes[8] & 0xc0);
}

test "the same time and entropy give the same ids, and each id is new" {
    var first: Source = .init(1000, @splat(1));
    var second: Source = .init(1000, @splat(1));

    const a = first.next(NodeId);
    const b = first.next(NodeId);

    try testing.expect(a.eql(second.next(NodeId)));
    try testing.expect(b.eql(second.next(NodeId)));
    try testing.expect(!a.eql(b));
}

test "a time outside the range of an id is clamped" {
    var source: Source = .init(-5, @splat(0));

    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 0, 0 }, source.next(NodeId).bytes[0..6]);
}
