// SPDX-License-Identifier: MPL-2.0

//! The zone of the local time: how far that is ahead of UTC, and when this
//! changes. A Unix keeps it in a file (RFC 8536), which lists the changes
//! up to some year and gives those after it as a rule.

const builtin = @import("builtin");
const std = @import("std");

const Allocator = std.mem.Allocator;
const epoch = std.time.epoch;

pub const Zone = union(enum) {
    utc,
    file: std.Tz,
    /// Windows tells how far the local time is ahead now, and that is what
    /// it is asked for.
    windows,

    /// The zone of the system, or UTC where it does not say. It lives in
    /// `arena`.
    pub fn ofSystem(arena: Allocator, io: std.Io) Allocator.Error!Zone {
        if (builtin.os.tag == .windows) return .windows;

        const bytes = std.Io.Dir.cwd().readFileAlloc(io, "/etc/localtime", arena, .limited(file_len)) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => .utc,
        };

        return if (try read(arena, bytes)) |told| .{ .file = told } else .utc;
    }

    /// The minutes that the local time is ahead of UTC at `time`, which is
    /// in milliseconds since the Unix epoch.
    pub fn offset(zone: Zone, time: i64) i32 {
        return switch (zone) {
            .utc => 0,
            .file => |told| @divFloor(ofFile(told, @divFloor(time, std.time.ms_per_s)), std.time.s_per_min),
            .windows => if (builtin.os.tag == .windows) ofWindows() else unreachable,
        };
    }
};

/// The bytes that a file may have, many times those of the longest.
const file_len: usize = 1 << 16;

/// Null for bytes that are no file of a zone.
fn read(arena: Allocator, bytes: []const u8) Allocator.Error!?std.Tz {
    if (!whole(bytes)) return null;

    var reader: std.Io.Reader = .fixed(bytes);

    return std.Tz.parse(arena, &reader) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

/// Whether a file holds as much as its headers count, and no leap second
/// that is beyond reason. The parser of the standard library reckons with
/// both as they are, and takes memory by the counts before it reads on.
fn whole(bytes: []const u8) bool {
    const header_len = 44;

    var rest = bytes;

    // What a file of the first version holds, and then the same with times
    // of twice the length.
    inline for (.{ i32, i64 }) |Time| {
        if (rest.len < header_len) return false;

        var counts: [6]u64 = undefined;

        for (&counts, 0..) |*count, index| count.* = std.mem.readInt(u32, rest[20 + 4 * index ..][0..4], .big);

        const universal, const standard, const leaps, const changes, const kinds, const names = counts;
        const leap_len = @sizeOf(Time) + 4;
        const before = changes * (@sizeOf(Time) + 1) + kinds * 6 + names;
        const len = before + leaps * leap_len + universal + standard;

        if (len > rest.len - header_len) return false;

        for (0..@intCast(leaps)) |leap| {
            const record = rest[@intCast(header_len + before + leap * leap_len)..][0..leap_len];
            const time = std.mem.readInt(Time, record[0..@sizeOf(Time)], .big);
            const seconds = std.mem.readInt(i32, record[@sizeOf(Time)..], .big);

            if (std.math.cast(u40, time) == null or std.math.cast(i8, seconds) == null) return false;
        }

        if (rest["TZif".len] == 0) break;

        rest = rest[@intCast(header_len + len)..];
    }

    return true;
}

/// The seconds that a file tells for `time`, which is in seconds.
fn ofFile(told: std.Tz, time: i64) i32 {
    const changes = told.transitions;

    if (changes.len != 0 and time < changes[changes.len - 1].ts) {
        var at = changes.len;

        while (at != 0) {
            at -= 1;

            if (changes[at].ts <= time) return changes[at].timetype.offset;
        }

        // Before the first change the first of the kinds holds.
        return told.timetypes[0].offset;
    }

    if (told.footer) |footer| {
        if (Rule.read(footer)) |rule| return rule.offset(time);
    }

    return if (changes.len == 0) told.timetypes[0].offset else changes[changes.len - 1].timetype.offset;
}

/// The bias of the kernel, which every process can read, in units of a
/// hundred nanoseconds that UTC is ahead of the local time.
fn ofWindows() i32 {
    const bias = &std.os.windows.SharedUserData.TimeZoneBias;

    // The first half is read again when a change fell between the two.
    while (true) {
        const high = @as(*const volatile i32, @ptrCast(&bias.High1Time)).*;
        const low = @as(*const volatile u32, @ptrCast(&bias.LowPart)).*;

        if (@as(*const volatile i32, @ptrCast(&bias.High2Time)).* != high) continue;

        const units = @as(i64, high) << 32 | low;

        return @intCast(-@divTrunc(units, 60 * 10_000_000));
    }
}

/// How the local time changes from year to year, as POSIX writes it in the
/// variable `TZ`, such as `CET-1CEST,M3.5.0,M10.5.0/3`. Every number is in
/// seconds.
const Rule = struct {
    standard: i32,
    /// Null where the time never changes.
    summer: ?Summer = null,

    const Summer = struct {
        offset: i32,
        begins: Day,
        ends: Day,
    };

    /// The day of a month on which a time of the clock is reached: the
    /// first, second, third, or fourth of a weekday, or its last.
    const Day = struct {
        month: u4,
        week: u3,
        weekday: u3,
        clock: i32 = 2 * std.time.s_per_hour,

        /// The seconds from the epoch to that time, were it in UTC.
        fn in(day: Day, year: epoch.Year) i64 {
            const month: epoch.Month = @fromBackingInt(day.month);

            var days: i64 = 0;

            for (epoch.epoch_year..year) |passed| days += epoch.getDaysInYear(@intCast(passed));
            for (1..day.month) |passed| days += epoch.getDaysInMonth(year, @fromBackingInt(@as(u4, @intCast(passed))));

            // The epoch began on a Thursday.
            const first = @mod(days + 4, 7);
            const until: i64 = @mod(day.weekday - first, 7) + 7 * @as(i64, day.week - 1);

            days += if (until < epoch.getDaysInMonth(year, month)) until else until - 7;

            return days * std.time.s_per_day + day.clock;
        }
    };

    /// Null for what is no rule, and for one that counts the days of a
    /// year, which no zone is written with.
    fn read(text: []const u8) ?Rule {
        var reader: Reader = .{ .rest = text };

        if (!reader.name()) return null;

        const standard = -(reader.clock() orelse return null);

        if (reader.rest.len == 0) return .{ .standard = standard };
        if (!reader.name()) return null;

        // Summer time is an hour ahead unless the rule says otherwise.
        const ahead = if (reader.rest.len != 0 and reader.rest[0] == ',') standard + std.time.s_per_hour else -(reader.clock() orelse return null);
        const begins = reader.day() orelse return null;
        const ends = reader.day() orelse return null;

        return if (reader.rest.len == 0) .{ .standard = standard, .summer = .{ .offset = ahead, .begins = begins, .ends = ends } } else null;
    }

    fn offset(rule: Rule, time: i64) i32 {
        const summer = rule.summer orelse return rule.standard;
        const seconds: epoch.EpochSeconds = .{ .secs = @intCast(@max(time + rule.standard, 0)) };
        const year = seconds.getEpochDay().calculateYearDay().year;

        // Each is told by the clock that it ends.
        const begins = summer.begins.in(year) - rule.standard;
        const ends = summer.ends.in(year) - summer.offset;

        // South of the equator the year begins in summer.
        const within = if (begins < ends) begins <= time and time < ends else begins <= time or time < ends;

        return if (within) summer.offset else rule.standard;
    }

    const Reader = struct {
        rest: []const u8,

        /// Passes over a name: letters, or anything in angle brackets.
        fn name(reader: *Reader) bool {
            const rest = reader.rest;

            const len = if (rest.len != 0 and rest[0] == '<')
                (std.mem.findScalar(u8, rest, '>') orelse return false) + 1
            else for (rest, 0..) |byte, index| {
                if (!std.ascii.isAlphabetic(byte)) break index;
            } else rest.len;

            reader.rest = rest[len..];

            return len >= 3;
        }

        /// Hours, and after a colon minutes and seconds, with a sign.
        fn clock(reader: *Reader) ?i32 {
            const signed = reader.rest.len != 0 and (reader.rest[0] == '-' or reader.rest[0] == '+');
            const sign: i32 = if (signed and reader.rest[0] == '-') -1 else 1;

            if (signed) reader.rest = reader.rest[1..];

            var seconds = std.time.s_per_hour * @as(i32, reader.number() orelse return null);

            for ([_]i32{ std.time.s_per_min, 1 }) |unit| {
                if (!reader.passed(':')) break;

                seconds += unit * @as(i32, reader.number() orelse return null);
            }

            return sign * seconds;
        }

        fn day(reader: *Reader) ?Day {
            if (!reader.passed(',') or !reader.passed('M')) return null;

            const month = reader.number() orelse return null;
            const week = if (reader.passed('.')) reader.number() orelse return null else return null;
            const weekday = if (reader.passed('.')) reader.number() orelse return null else return null;

            if (month == 0 or month > 12 or week == 0 or week > 5 or weekday > 6) return null;

            var made: Day = .{ .month = @intCast(month), .week = @intCast(week), .weekday = @intCast(weekday) };

            if (reader.passed('/')) made.clock = reader.clock() orelse return null;

            return made;
        }

        fn passed(reader: *Reader, byte: u8) bool {
            if (reader.rest.len == 0 or reader.rest[0] != byte) return false;

            reader.rest = reader.rest[1..];

            return true;
        }

        fn number(reader: *Reader) ?u8 {
            const len = for (reader.rest, 0..) |byte, index| {
                if (!std.ascii.isDigit(byte)) break index;
            } else reader.rest.len;

            defer reader.rest = reader.rest[len..];

            return std.fmt.parseInt(u8, reader.rest[0..len], 10) catch null;
        }
    };
};

const testing = std.testing;

test "a rule tells when the local time changes, on either side of the equator" {
    const hour = std.time.s_per_hour;

    const cases = [_]struct { []const u8, i64, i32 }{
        // Berlin, to the second at which each change of 2026 falls.
        .{ "CET-1CEST,M3.5.0,M10.5.0/3", 1_774_745_999, hour },
        .{ "CET-1CEST,M3.5.0,M10.5.0/3", 1_774_746_000, 2 * hour },
        .{ "CET-1CEST,M3.5.0,M10.5.0/3", 1_792_889_999, 2 * hour },
        .{ "CET-1CEST,M3.5.0,M10.5.0/3", 1_792_890_000, hour },
        // New York, from the second Sunday of March to the first of
        // November.
        .{ "EST5EDT,M3.2.0,M11.1.0", 1_772_953_199, -5 * hour },
        .{ "EST5EDT,M3.2.0,M11.1.0", 1_772_953_200, -4 * hour },
        .{ "EST5EDT,M3.2.0,M11.1.0", 1_793_512_799, -4 * hour },
        .{ "EST5EDT,M3.2.0,M11.1.0", 1_793_512_800, -5 * hour },
        // Sydney has its summer over the new year.
        .{ "AEST-10AEDT,M10.1.0,M4.1.0/3", 1_767_225_600, 11 * hour },
        .{ "AEST-10AEDT,M10.1.0,M4.1.0/3", 1_782_864_000, 10 * hour },
        // Dublin calls its summer the standard, and goes back in winter.
        .{ "IST-1GMT0,M10.5.0,M3.5.0/1", 1_767_225_600, 0 },
        .{ "IST-1GMT0,M10.5.0,M3.5.0/1", 1_782_864_000, hour },
        // A change on the hour before the day begins.
        .{ "<-02>2<-01>,M3.5.0/-1,M10.5.0/0", 1_782_864_000, -hour },
        .{ "IST-5:30", 1_782_864_000, 5 * hour + 1800 },
        .{ "<+0545>-5:45", 0, 5 * hour + 2700 },
        .{ "UTC0", 0, 0 },
    };

    for (cases, 0..) |case, number| {
        errdefer std.debug.print("case {d}\n", .{number});

        const text, const time, const expected = case;

        try testing.expectEqual(expected, Rule.read(text).?.offset(time));
    }

    for ([_][]const u8{ "", "CET", "C-1", "CET-1CEST", "CET-1CEST,M3.5.0", "CET-1CEST,J60,J300", "CET-1CEST,M13.5.0,M10.5.0", "CET-1CEST,M3.6.0,M10.5.0", "CET-1CEST,M3.5.7,M10.5.0", "CET-1CEST,M3.5.0,M10.5.0x", "<CET-1", "CET-999" }) |text| {
        try testing.expectEqual(null, Rule.read(text));
    }
}

test "a file is asked for its changes, and for its rule after the last of them" {
    var kinds = [_]std.tz.Timetype{
        .{ .offset = 3208, .flags = 0, .name_data = @splat(0) },
        .{ .offset = 7200, .flags = 1, .name_data = @splat(0) },
        .{ .offset = 3600, .flags = 0, .name_data = @splat(0) },
    };

    const changes = [_]std.tz.Transition{ .{ .ts = 100, .timetype = &kinds[1] }, .{ .ts = 200, .timetype = &kinds[2] } };

    var told: std.Tz = .{ .allocator = testing.failing_allocator, .transitions = &changes, .timetypes = &kinds, .leapseconds = &.{}, .footer = "CET-1CEST,M3.5.0,M10.5.0/3" };

    const zone: Zone = .{ .file = told };

    // A minute that is not whole is none.
    try testing.expectEqual(53, zone.offset(99_999));
    try testing.expectEqual(120, zone.offset(100_000));
    try testing.expectEqual(120, zone.offset(199_999));
    try testing.expectEqual(60, zone.offset(200_000));
    try testing.expectEqual(120, zone.offset(1_774_746_000_000));

    // Without a rule the last change holds.
    told.footer = null;

    try testing.expectEqual(3600, ofFile(told, 1_774_746_000));

    told.transitions = &.{};

    try testing.expectEqual(3208, ofFile(told, 1_774_746_000));
    try testing.expectEqual(0, (Zone{ .utc = {} }).offset(1_774_746_000_000));
}

test "a file is read when it is whole, whatever it counts" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();

    // The header with one kind and a name of four bytes, and then the two:
    // an hour ahead of UTC, called CET.
    const counts = "\x00\x00\x00\x01\x00\x00\x00\x04";
    const kind = "\x00\x00\x0e\x10\x00\x00" ++ "CET\x00";
    const footer = "\nCET-1CEST,M3.5.0,M10.5.0/3\n";
    const block = "TZif2" ++ @as([15 + 4 * 4]u8, @splat(0)) ++ counts ++ kind;
    const file = block ++ block ++ footer;
    const zone: Zone = .{ .file = (try read(arena, file)).? };

    try testing.expectEqual(60, zone.offset(1_774_745_999_000));
    try testing.expectEqual(120, zone.offset(1_774_746_000_000));

    for (0..file.len) |len| try testing.expectEqual(null, try read(arena, file[0..len]));

    // Each count in turn, in either header.
    for ([_]usize{ 0, block.len }) |start| {
        for (0..6) |count| {
            var damaged = file.*;

            damaged[start + 20 + 4 * count] = 0x40;

            try testing.expectEqual(null, try read(arena, &damaged));
        }
    }

    // Two leap seconds after the kind, and none in the first block.
    const leaping = "TZif2" ++ @as([15 + 2 * 4]u8, @splat(0)) ++ "\x00\x00\x00\x02\x00\x00\x00\x00" ++ counts ++ kind;
    const first = "\x00\x00\x00\x00\x04\xb2\x58\x00\x00\x00\x00\x01";
    const later = "\x00\x00\x00\x00\x05\xa4\xec\x01";

    try testing.expect(try read(arena, block ++ leaping ++ first ++ later ++ "\x00\x00\x00\x02" ++ footer) != null);

    // The parser would add one to each of these.
    for ([_][]const u8{
        block ++ leaping ++ first ++ later ++ "\x7f\xff\xff\xff" ++ footer,
        block ++ leaping ++ "\x00\x00\x7f\xff\xff\xff\xff\xff\x00\x00\x00\x01" ++ later ++ "\x00\x00\x00\x02" ++ footer,
    }) |beyond| try testing.expectEqual(null, try read(arena, beyond));
}

test "the zone of the system is within a day of UTC" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const zone: Zone = try .ofSystem(arena.allocator(), testing.io);

    try testing.expect(@abs(zone.offset(1_774_746_000_000)) < 24 * 60);
}
