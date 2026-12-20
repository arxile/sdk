// SPDX-License-Identifier: MPL-2.0

//! The source of ids. The kernel has neither a clock nor random numbers of
//! its own, so an id is made from the time and the entropy of the input.

const std = @import("std");

/// The random bits come from the keystream of ChaCha20 (RFC 8439) under
/// the entropy as the key. The cipher is named, and not taken through a
/// default of the standard library, so that the same input gives the same
/// ids under any release of the compiler.
const Cipher = std.crypto.stream.chacha.ChaCha20IETF;

pub const entropy_len = Cipher.key_length;

pub const Source = struct {
    /// Milliseconds since the Unix epoch.
    now: i64,
    entropy: [entropy_len]u8,
    /// The block of the keystream the next id takes.
    block: u32 = 0,

    pub fn init(now: i64, entropy: [entropy_len]u8) Source {
        return .{ .now = now, .entropy = entropy };
    }

    /// A UUID of version 7 (RFC 9562, section 5.7): 48 bits of the time in
    /// milliseconds, then random bits under the version and the variant.
    pub fn next(source: *Source, comptime Id: type) Id {
        var bytes: [16]u8 = undefined;

        Cipher.stream(&bytes, source.block, source.entropy, @splat(0));

        source.block += 1;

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
    try testing.expectEqual(0x70, id.bytes[6] & 0xf0);
    try testing.expectEqual(0x80, id.bytes[8] & 0xc0);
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

test "the ids of a fixed input do not change" {
    var source: Source = .init(0x0193_a5c0_7e11, @splat(1));

    const first = source.next(NodeId).toText();
    const second = source.next(NodeId).toText();

    try testing.expectEqualStrings("0193a5c0-7e11-76c4-a566-a61cc55c3ca8", &first);
    try testing.expectEqualStrings("0193a5c0-7e11-76c2-84fb-698daea45b52", &second);
}

test "the keystream is that of the standard" {
    // RFC 8439, section 2.3.2: the start of the block for this key, nonce,
    // and counter.
    var key: [Cipher.key_length]u8 = undefined;

    for (&key, 0..) |*byte, index| byte.* = @intCast(index);

    var start: [16]u8 = undefined;

    Cipher.stream(&start, 1, key, .{ 0, 0, 0, 9, 0, 0, 0, 0x4a, 0, 0, 0, 0 });

    try testing.expectEqualSlices(u8, &.{
        0x10, 0xf1, 0xe7, 0xe4, 0xd1, 0x3b, 0x59, 0x15,
        0x50, 0x0f, 0xdd, 0x1f, 0xa3, 0x20, 0x71, 0xc4,
    }, &start);
}
