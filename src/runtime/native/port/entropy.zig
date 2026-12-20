// SPDX-License-Identifier: MPL-2.0

//! The entropy: where the random bits of the kernel's ids come from.

const std = @import("std");
const kernel = @import("kernel");

/// Named, and not taken through a default of the standard library, so that
/// a seed gives the same run under any release of the compiler.
const Cipher = std.crypto.stream.chacha.ChaCha20IETF;

pub const Entropy = union(enum) {
    /// The generator of the system.
    system: std.Io,
    /// The keystream of ChaCha20 (RFC 8439) under a seed, so that a run
    /// repeats.
    seeded: Seeded,

    pub const Seeded = struct {
        key: [Cipher.key_length]u8,
        /// The block of the keystream the next portion takes. It wraps,
        /// and the kernel passes over an id that a repeated portion makes.
        block: u32 = 0,

        pub fn init(seed: u64) Seeded {
            var key: [Cipher.key_length]u8 = @splat(0);

            std.mem.writeInt(u64, key[0..8], seed, .little);

            return .{ .key = key };
        }
    };

    /// Fills `portion` for one step of the kernel.
    pub fn fill(entropy: *Entropy, portion: *[kernel.entropy_len]u8) void {
        switch (entropy.*) {
            .system => |io| io.random(portion),
            .seeded => |*seeded| {
                Cipher.stream(portion, seeded.block, seeded.key, @splat(0));

                seeded.block +%= 1;
            },
        }
    }
};

const testing = std.testing;

test "a seed gives the same portions, and each portion is new" {
    var one: Entropy = .{ .seeded = .init(7) };
    var two: Entropy = .{ .seeded = .init(7) };
    var other: Entropy = .{ .seeded = .init(8) };

    var first: [kernel.entropy_len]u8 = undefined;
    var second: [kernel.entropy_len]u8 = undefined;
    var again: [kernel.entropy_len]u8 = undefined;
    var differs: [kernel.entropy_len]u8 = undefined;

    one.fill(&first);
    one.fill(&second);
    two.fill(&again);
    other.fill(&differs);

    try testing.expectEqualSlices(u8, &first, &again);
    try testing.expect(!std.mem.eql(u8, &first, &second));
    try testing.expect(!std.mem.eql(u8, &first, &differs));
}

test "the first portion of the seed zero is that of the standard" {
    // RFC 8439, appendix A.1, test vector 1: the keystream under a key, a
    // nonce, and a counter of zeros.
    var entropy: Entropy = .{ .seeded = .init(0) };
    var portion: [kernel.entropy_len]u8 = undefined;

    entropy.fill(&portion);

    try testing.expectEqualSlices(u8, &.{
        0x76, 0xb8, 0xe0, 0xad, 0xa0, 0xf1, 0x3d, 0x90,
        0x40, 0x5d, 0x6a, 0xe5, 0x53, 0x86, 0xbd, 0x28,
        0xbd, 0xd2, 0x19, 0xb8, 0xa0, 0x8d, 0xed, 0x1a,
        0xa8, 0x36, 0xef, 0xcc, 0x8b, 0x77, 0x0d, 0xc7,
    }, &portion);
}
