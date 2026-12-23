// SPDX-License-Identifier: MPL-2.0

//! The macros of a text: names in double braces that stand for something
//! else, in the spellings of Character Card V3 and of SillyTavern. An inner
//! macro is replaced before the one it lies in. What a macro gives is not
//! looked at again, so a name that holds braces of its own does nothing.
//! What is no macro stays as it is written.

const std = @import("std");
const protocol = @import("protocol");

const Allocator = std.mem.Allocator;
const Card = protocol.definition.Card;
const DefinitionId = protocol.id.DefinitionId;
const Moment = protocol.model.Moment;
const epoch = std.time.epoch;

pub const Error = error{
    /// The text comes to more than it may.
    TooLong,
} || Allocator.Error;

/// The macros, by their names in small letters. Any other is unknown.
pub const Macro = enum {
    @"//",
    comment,
    hidden_key,

    char,
    charifnotgroup,
    group,
    groupnotmuted,
    notchar,
    user,

    chardescription,
    charpersonality,
    charscenario,
    description,
    original,
    persona,
    personality,
    scenario,

    pick,
    random,
    roll,

    date,
    datetimeformat,
    isodate,
    isotime,
    time,
    weekday,

    newline,
    noop,
    reverse,
    trim,

    /// The dice of one throw. More is no throw, and stays as it is written.
    pub const max_dice: u32 = 1000;

    /// The letters for which `datetimeformat` puts a part of the time.
    pub const Letters = Local.Token;

    /// The macros by their names, whatever the case.
    const by_name: std.StaticStringMapWithEql(Macro, std.static_string_map.eqlAsciiIgnoreCase) = .initEnum();

    /// What is known of a macro before it is replaced.
    const Nature = struct {
        /// Whether it means something with an argument, without one, or
        /// either way.
        argument: enum { either, none, some } = .none,
        /// What it gives: something drawn, the name of a participant, or any
        /// other text.
        gives: enum { draw, name, text } = .text,
    };

    fn nature(macro: Macro) Nature {
        return switch (macro) {
            .@"//", .comment, .hidden_key => .{ .argument = .either },
            .char, .charifnotgroup, .group, .groupnotmuted, .notchar, .user => .{ .gives = .name },
            .chardescription, .charpersonality, .charscenario, .description, .original, .persona, .personality, .scenario => .{},
            .pick, .random, .roll => .{ .argument = .some, .gives = .draw },
            .date, .isodate, .isotime, .time, .weekday => .{},
            .datetimeformat, .reverse => .{ .argument = .some },
            .newline, .noop, .trim => .{},
        };
    }
};

/// How deep macros may lie in one another, since the renderer calls itself
/// for each. One that lies deeper is text.
const max_depth: u8 = 16;

/// The openings of one text. Each takes memory that is many times its two
/// bytes.
const max_marks: usize = 1 << 16;

/// The bytes that `{{trim}}` takes away around it.
const line_breaks = "\r\n";

/// What decides a draw. It is named, so that what was drawn once is drawn
/// again under any release of the compiler.
const Hash = std.crypto.auth.siphash.SipHash64(2, 4);

/// Where a text lies, by which its chances are its own.
pub const Place = struct {
    definition: DefinitionId,
    /// The id of the element, or a name for what has none.
    element: []const u8,
};

pub const Names = struct {
    /// Who speaks, and to whom.
    char: []const u8,
    user: []const u8,
    /// Every character.
    group: []const u8,
    /// Everyone but who speaks.
    others: []const u8,
};

pub fn Held(comptime T: type) type {
    return struct {
        definition: DefinitionId,
        body: *const T,
    };
}

/// What the definitions of a generation say.
pub const Members = struct {
    card: ?Held(Card) = null,
    personas: []const Persona = &.{},

    pub const Persona = struct {
        definition: DefinitionId,
        /// The human whose it is.
        user: []const u8,
        body: *const protocol.definition.Persona,

        /// Where the text lies. A macro names it and a slot holds it, and
        /// what is picked in it is the same in both.
        pub const element: []const u8 = "description";
    };
};

/// What the macros of a text stand for.
pub const Scope = struct {
    /// When the text is rendered, and what decides its chances. The time is
    /// that of UTC where the offset is null.
    moment: Moment,
    /// The seed of what is chosen once and stays.
    settled: u32,
    place: Place,
    names: Names,
    /// Null for a text that may not name what the definitions say: one of
    /// their own, which could name itself, and a message, whose author must
    /// not read them.
    members: ?*const Members = null,
    /// The text that this one stands in the place of, where it does.
    original: ?[]const u8 = null,

    /// The scope of a text that a definition holds at `element`.
    pub fn within(scope: Scope, definition: DefinitionId, element: []const u8) Scope {
        return .{
            .moment = scope.moment,
            .settled = scope.settled,
            .place = .{ .definition = definition, .element = element },
            .names = scope.names,
        };
    }
};

/// The text with its macros replaced, in `arena`, or `text` itself where it
/// has none. `left` is how many bytes it may still take: those it comes to,
/// those thrown away on the way, those of the texts that it names, and one
/// for each die.
pub fn render(arena: Allocator, scope: Scope, text: []const u8, left: *usize) Error![]const u8 {
    if (std.mem.findAny(u8, text, "{}") == null) {
        try spend(left, text.len);

        return text;
    }

    var rendering: Rendering = .{
        .arena = arena,
        .scope = scope,
        .text = text,
        .marks = try find(arena, text),
        .left = left,
        .out = try .initCapacity(arena, text.len),
    };

    try rendering.span(.{ .from = 0, .to = text.len, .first = 0 }, 0);

    return rendering.out.items;
}

/// As `render`, for a text that another one names or that is written several
/// times. What is read of it counts as well, since it may come to nothing.
pub fn renderAgain(arena: Allocator, scope: Scope, text: []const u8, left: *usize) Error![]const u8 {
    try spend(left, text.len);

    return render(arena, scope, text, left);
}

/// Whether `text` has a macro that gives the name of a participant.
pub fn namesParticipant(arena: Allocator, text: []const u8) Error!bool {
    for (try find(arena, text)) |mark| {
        if (mark.macro) |macro| {
            if (macro.nature().gives == .name) return true;
        }
    }

    return false;
}

fn spend(left: *usize, len: usize) error{TooLong}!void {
    left.* = std.math.sub(usize, left.*, len) catch return error.TooLong;
}

/// Two braces that open, and the two that close them.
const Mark = struct {
    open: u32,
    close: u32 = 0,
    /// How many marks lie in this one. They follow it.
    within: u32 = 0,
    macro: ?Macro = null,
    /// How many macros before it are drawn. It stays when the text around
    /// them is corrected, and so does what was drawn.
    number: u32 = 0,

    /// The name of the macro, and where what it is given begins.
    fn read(mark: Mark, text: []const u8) struct { name: []const u8, from: usize } {
        const content = text[mark.open + 2 .. mark.close];
        const named = std.mem.trimStart(u8, content, &std.ascii.whitespace);

        // A comment needs nothing to part it from its name.
        const len: usize = if (std.mem.startsWith(u8, named, "//"))
            2
        else
            std.mem.findAny(u8, named, &std.ascii.whitespace ++ ":{") orelse named.len;

        return .{ .name = named[0..len], .from = mark.close - named.len + len };
    }
};

/// Finds the marks of a text in the order in which they open. It goes over
/// the text once, whatever is left open, and that is text.
fn find(arena: Allocator, text: []const u8) Error![]const Mark {
    const most: usize = @min(std.mem.count(u8, text, "{{"), max_marks);

    var marks: std.ArrayList(Mark) = try .initCapacity(arena, most);
    // Those that nothing closed yet.
    var open: std.ArrayList(usize) = try .initCapacity(arena, most);
    var at: usize = 0;

    while (std.mem.findAnyPos(u8, text, at, "\\{}")) |found| {
        const rest = text[found..];

        at = found + 1;

        if (std.mem.startsWith(u8, rest, "\\{\\{") or std.mem.startsWith(u8, rest, "\\}\\}")) {
            at = found + 4;
        } else if (std.mem.startsWith(u8, rest, "{{") and !std.mem.startsWith(u8, rest, "{{{")) {
            // Of more than two the last two open.
            if (marks.items.len == max_marks) return error.TooLong;

            open.appendAssumeCapacity(marks.items.len);
            marks.appendAssumeCapacity(.{ .open = @intCast(found) });

            at = found + 2;
        } else if (std.mem.startsWith(u8, rest, "}}")) {
            const index = open.pop() orelse continue;
            const mark = &marks.items[index];

            mark.close = @intCast(found);
            mark.within = @intCast(marks.items.len - index - 1);

            at = found + 2;
        }
    }

    marks.orderedRemoveMany(open.items);

    var number: u32 = 0;

    for (marks.items) |*mark| {
        const macro = Macro.by_name.get(mark.read(text).name) orelse continue;

        mark.macro = macro;
        mark.number = number;

        number += @intFromBool(macro.nature().gives == .draw);
    }

    return marks.items;
}

/// A stretch of a text, and the first mark that opens in it or after.
const Span = struct {
    from: usize,
    to: usize,
    first: usize,

    fn trimmed(stretch: Span, text: []const u8) Span {
        const kept = std.mem.trim(u8, text[stretch.from..stretch.to], &std.ascii.whitespace);
        const from = kept.ptr - text.ptr;

        return .{ .from = from, .to = from + kept.len, .first = stretch.first };
    }
};

const Rendering = struct {
    arena: Allocator,
    scope: Scope,
    text: []const u8,
    marks: []const Mark,
    left: *usize,
    out: std.ArrayList(u8),
    /// The line breaks that come next are taken away.
    trimming: bool = false,
    /// The text is an option of a list that commas part.
    listed: bool = false,

    fn span(r: *Rendering, stretch: Span, depth: u8) Error!void {
        var at = stretch.from;
        var index = stretch.first;

        while (index < r.marks.len and r.marks[index].open < stretch.to) {
            const mark = r.marks[index];

            try r.literal(r.text[at..mark.open]);
            try r.macro(index, depth);

            at = mark.close + 2;
            index += 1 + mark.within;
        }

        try r.literal(r.text[at..stretch.to]);
    }

    fn macro(r: *Rendering, index: usize, depth: u8) Error!void {
        const mark = r.marks[index];

        if (depth == max_depth) return r.put(r.text[mark.open .. mark.close + 2]);

        if (mark.macro) |known| {
            if (try r.replace(known, index, depth) == .written) return;
        }

        try r.put("{{");
        try r.span(.{ .from = mark.open + 2, .to = mark.close, .first = index + 1 }, depth + 1);
        try r.put("}}");
    }

    /// What became of a macro. One that means nothing where it stands is
    /// text, and nothing is written of it and nothing in it replaced.
    const Became = enum { text, written };

    /// Writes what a macro stands for.
    fn replace(r: *Rendering, known: Macro, index: usize, depth: u8) Error!Became {
        const scope = r.scope;
        const mark = r.marks[index];
        const argument = r.argumentOf(index);
        const empty = argument.from == argument.to;

        switch (known.nature().argument) {
            .either => {},
            .none => if (!empty) return .text,
            .some => if (empty) return .text,
        }

        switch (known) {
            // What lies in them is not looked at.
            .@"//", .comment, .hidden_key => {},

            .char => try r.put(scope.names.char),
            .charifnotgroup, .group, .groupnotmuted => try r.put(scope.names.group),
            .notchar => try r.put(scope.names.others),
            .user => try r.put(scope.names.user),

            .chardescription, .description => return r.member("description"),
            .charpersonality, .personality => return r.member("personality"),
            .charscenario, .scenario => return r.member("scenario"),
            .original => try r.put(scope.original orelse return .text),
            .persona => for ((scope.members orelse return .text).personas, 0..) |persona, number| {
                var inner = scope.within(persona.definition, Members.Persona.element);

                inner.names.user = persona.user;

                if (number != 0) try r.put("\n");

                try r.join(try renderAgain(r.arena, inner, persona.body.description orelse "", r.left));
            },

            .pick => try r.option(argument, scope.settled, mark.number, depth),
            .random => try r.option(argument, scope.moment.seed, mark.number, depth),
            .roll => {
                const given = try r.apart(argument, depth);

                const dice = Dice.read(given) orelse {
                    // What lies in it is replaced already. Were it done
                    // again, each throw around another would double that.
                    try r.put(r.text[mark.open..argument.from]);
                    try r.put(given);
                    try r.put(r.text[argument.to .. mark.close + 2]);

                    return .written;
                };

                try spend(r.left, dice.count);

                var sum: i64 = dice.more;

                for (0..dice.count) |die| sum += 1 + r.draw(scope.moment.seed, mark.number, @intCast(die), dice.sides);

                try r.put(try r.arena.print("{d}", .{sum}));
            },

            .date => try r.formatted("MMMM D, YYYY"),
            .datetimeformat => try r.formatted(try r.apart(argument, depth)),
            .isodate => try r.formatted("YYYY-MM-DD"),
            .isotime => try r.formatted("HH:mm"),
            .time => try r.formatted("h:mm A"),
            .weekday => try r.formatted("dddd"),

            .newline => try r.put("\n"),
            .noop => {},
            .reverse => {
                var rest = try r.apart(argument, depth);

                // By whole characters.
                while (rest.len != 0) {
                    var start = rest.len - 1;

                    while (start != 0 and rest[start] & 0xc0 == 0x80) start -= 1;

                    try r.put(rest[start..]);

                    rest = rest[0..start];
                }
            },
            .trim => {
                r.out.items.len = std.mem.trimEnd(u8, r.out.items, line_breaks).len;
                r.trimming = true;
            },
        }

        return .written;
    }

    /// Writes what the card says in a member of that name, and nothing
    /// where it says nothing.
    fn member(r: *Rendering, comptime name: []const u8) Error!Became {
        const members = r.scope.members orelse return .text;
        const held = members.card orelse return .written;
        const text = @field(held.body, name) orelse return .written;

        try r.join(try renderAgain(r.arena, r.scope.within(held.definition, name), text, r.left));

        return .written;
    }

    /// What a macro is given, after one or two colons or a space.
    fn argumentOf(r: *const Rendering, index: usize) Span {
        const mark = r.marks[index];
        const given = std.mem.trimStart(u8, r.text[mark.read(r.text).from..mark.close], &std.ascii.whitespace);
        const bare = std.mem.cutPrefix(u8, given, "::") orelse std.mem.cutPrefix(u8, given, ":") orelse given;

        const whole: Span = .{ .from = mark.close - bare.len, .to = mark.close, .first = index + 1 };

        return whole.trimmed(r.text);
    }

    /// Writes one of the options of a list. Double colons part them, and
    /// commas where there are none.
    fn option(r: *Rendering, list: Span, seed: u32, number: u32, depth: u8) Error!void {
        var options: Options = .{ .text = r.text, .marks = r.marks, .rest = list, .separator = "::" };
        var count = options.count();

        const listed = count == 1;

        if (listed) {
            options.separator = ",";
            count = options.count();
        }

        for (0..r.draw(seed, number, 0, count)) |_| _ = options.next();

        const before = r.listed;

        r.listed = listed;
        defer r.listed = before;

        try r.span(options.next().?.trimmed(r.text), depth + 1);
    }

    /// The text of a stretch, apart from the rest.
    fn apart(r: *const Rendering, stretch: Span, depth: u8) Error![]const u8 {
        var inner = r.*;

        inner.out = .empty;
        inner.trimming = false;

        try inner.span(stretch, depth + 1);

        return inner.out.items;
    }

    /// A number below `count`, by the seed and by where the text asks for
    /// it.
    fn draw(r: *const Rendering, seed: u32, number: u32, die: u32, count: u32) u32 {
        var key: [Hash.key_length]u8 = @splat(0);
        var asked: [8]u8 = undefined;

        std.mem.writeInt(u32, key[0..4], seed, .little);
        std.mem.writeInt(u32, asked[0..4], number, .little);
        std.mem.writeInt(u32, asked[4..8], die, .little);

        var hash: Hash = .init(&key);

        hash.update(&r.scope.place.definition.bytes);
        hash.update(r.scope.place.element);
        hash.update(&asked);

        return @intCast(std.math.mulWide(u64, hash.finalInt(), count) >> 64);
    }

    /// Writes the time by the letters that Moment.js reads. What is none of
    /// them, and what stands in brackets, is written as it is.
    fn formatted(r: *Rendering, pattern: []const u8) Error!void {
        const local: Local = .of(r.scope.moment);
        // Where the last bracket closes. One that opens behind it is not
        // searched for its end, or a text of such would be searched anew
        // for each.
        const closed: usize = std.mem.findScalarLast(u8, pattern, ']') orelse 0;

        var at: usize = 0;

        while (at != pattern.len) {
            const rest = pattern[at..];

            if (rest[0] == '[' and at < closed) {
                const end = std.mem.findScalar(u8, rest, ']').?;

                try r.put(rest[1..end]);

                at += end + 1;

                continue;
            }

            // How often a letter is repeated says how it is meant.
            const run = rest[0 .. std.mem.findNone(u8, rest, rest[0..1]) orelse rest.len];

            try r.put(if (std.meta.stringToEnum(Local.Token, run)) |token| try local.tell(r.arena, token) else run);

            at += run.len;
        }
    }

    /// Writes text as its author wrote it, but for what the author escaped.
    fn literal(r: *Rendering, written: []const u8) Error!void {
        var rest = written;

        while (std.mem.findScalar(u8, rest, '\\')) |found| {
            const from = rest[found..];

            const said: []const u8, const len: usize = if (std.mem.startsWith(u8, from, "\\{\\{"))
                .{ "{{", 4 }
            else if (std.mem.startsWith(u8, from, "\\}\\}"))
                .{ "}}", 4 }
            else if (r.listed and std.mem.startsWith(u8, from, "\\,"))
                .{ ",", 2 }
            else
                .{ "\\", 1 };

            try r.put(rest[0..found]);
            try r.put(said);

            rest = from[len..];
        }

        try r.put(rest);
    }

    fn put(r: *Rendering, bytes: []const u8) Error!void {
        try spend(r.left, bytes.len);
        try r.join(bytes);
    }

    /// Adds what is counted already.
    fn join(r: *Rendering, bytes: []const u8) Allocator.Error!void {
        const kept = if (r.trimming) std.mem.trimStart(u8, bytes, line_breaks) else bytes;

        if (kept.len == 0) return;

        r.trimming = false;

        try r.out.appendSlice(r.arena, kept);
    }
};

/// The options of a list. What would part them parts nothing inside a macro
/// that lies in the list.
const Options = struct {
    text: []const u8,
    marks: []const Mark,
    /// Null once the last was taken.
    rest: ?Span,
    separator: []const u8,

    fn count(options: Options) u32 {
        var counted = options;
        var found: u32 = 0;

        while (counted.next() != null) found += 1;

        return found;
    }

    fn next(options: *Options) ?Span {
        const text = options.text;
        const marks = options.marks;

        var taken = options.rest orelse return null;
        var at = taken.from;
        var mark = taken.first;

        while (true) {
            const inner = mark < marks.len and marks[mark].open < taken.to;
            const stop: usize = if (inner) marks[mark].open else taken.to;

            while (std.mem.findPos(u8, text[0..stop], at, options.separator)) |found| {
                at = found + options.separator.len;

                // A comma that is said and parts nothing.
                if (options.separator[0] == ',' and found != 0 and text[found - 1] == '\\') continue;

                options.rest = .{ .from = at, .to = taken.to, .first = mark };
                taken.to = found;

                return taken;
            }

            if (!inner) {
                options.rest = null;

                return taken;
            }

            at = marks[mark].close + 2;
            mark += 1 + marks[mark].within;
        }
    }
};

/// A throw: so many dice of so many sides, and a number beside their sum.
const Dice = struct {
    count: u32,
    sides: u32,
    more: i64,

    /// Reads `20`, `d20`, `2d6`, and `2d6+1`. Null for what is no throw.
    fn read(text: []const u8) ?Dice {
        const count: u32, const rest: []const u8 = if (std.mem.findAny(u8, text, "dD")) |at|
            .{ if (at == 0) 1 else digits(text[0..at]) orelse return null, text[at + 1 ..] }
        else
            .{ 1, text };

        const sign = std.mem.findAny(u8, rest, "+-") orelse rest.len;
        const sides = digits(rest[0..sign]) orelse return null;

        const more: i64 = if (sign == rest.len) 0 else more: {
            const added: i64 = digits(rest[sign + 1 ..]) orelse return null;

            break :more if (rest[sign] == '-') -added else added;
        };

        if (count == 0 or count > Macro.max_dice or sides == 0) return null;

        return .{ .count = count, .sides = sides, .more = more };
    }

    /// A number of digits alone, where the parser of the standard library
    /// takes a sign and underscores as well.
    fn digits(text: []const u8) ?u32 {
        if (std.mem.findNone(u8, text, "0123456789") != null) return null;

        return std.fmt.parseInt(u32, text, 10) catch null;
    }
};

/// A time as a calendar and a clock have it.
const Local = struct {
    year: epoch.Year,
    month: epoch.Month,
    /// From Sunday, which is zero.
    weekday: u8,
    day: u8,
    hour: u8,
    minute: u8,
    second: u8,

    /// The end of the year 9999. A time may come from a file, and the
    /// calendar has no use for a later one.
    const last: i64 = 253_402_300_799_999;

    const months = [_][]const u8{
        "January", "February", "March",     "April",   "May",      "June",
        "July",    "August",   "September", "October", "November", "December",
    };

    const weekdays = [_][]const u8{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" };

    const Token = enum { A, D, DD, H, HH, M, MM, MMM, MMMM, YY, YYYY, a, ddd, dddd, h, hh, m, mm, s, ss };

    fn of(moment: Moment) Local {
        const ahead: i64 = moment.offset orelse 0;
        const shifted = moment.time +| ahead * std.time.ms_per_min;
        const seconds: epoch.EpochSeconds = .{ .secs = @intCast(@divTrunc(std.math.clamp(shifted, 0, last), std.time.ms_per_s)) };

        const day = seconds.getEpochDay();
        const in_year = day.calculateYearDay();
        const in_month = in_year.calculateMonthDay();
        const in_day = seconds.getDaySeconds();

        return .{
            .year = in_year.year,
            .month = in_month.month,
            // The epoch began on a Thursday.
            .weekday = std.math.comptimeMod(day.day + 4, weekdays.len),
            .day = in_month.day_index + 1,
            .hour = in_day.getHoursIntoDay(),
            .minute = in_day.getMinutesIntoHour(),
            .second = in_day.getSecondsIntoMinute(),
        };
    }

    fn tell(local: Local, arena: Allocator, token: Token) Allocator.Error![]const u8 {
        const half = if (local.hour % 12 == 0) 12 else local.hour % 12;

        return switch (token) {
            .A => if (local.hour < 12) "AM" else "PM",
            .a => if (local.hour < 12) "am" else "pm",
            .D => arena.print("{d}", .{local.day}),
            .DD => arena.print("{d:0>2}", .{local.day}),
            .ddd => weekdays[local.weekday][0..3],
            .dddd => weekdays[local.weekday],
            .H => arena.print("{d}", .{local.hour}),
            .HH => arena.print("{d:0>2}", .{local.hour}),
            .h => arena.print("{d}", .{half}),
            .hh => arena.print("{d:0>2}", .{half}),
            .M => arena.print("{d}", .{local.month.numeric()}),
            .MM => arena.print("{d:0>2}", .{local.month.numeric()}),
            .MMM => months[local.month.numeric() - 1][0..3],
            .MMMM => months[local.month.numeric() - 1],
            .m => arena.print("{d}", .{local.minute}),
            .mm => arena.print("{d:0>2}", .{local.minute}),
            .s => arena.print("{d}", .{local.second}),
            .ss => arena.print("{d:0>2}", .{local.second}),
            .YY => arena.print("{d:0>2}", .{local.year % 100}),
            .YYYY => arena.print("{d:0>4}", .{local.year}),
        };
    }
};

const testing = std.testing;

/// Bo speaks to Ann, on the evening of Wednesday, December 23, 2026, two
/// hours ahead of UTC.
const scene: Scope = .{
    .moment = .{ .time = 1_798_045_507_000, .offset = 120, .seed = 7 },
    .settled = 11,
    .place = .{ .definition = .{ .bytes = @splat(0xde) }, .element = "a text" },
    .names = .{ .char = "Bo", .user = "Ann", .group = "Bo, Cy", .others = "Ann, Cy" },
};

/// More than any text here takes.
const plenty: usize = 1 << 20;

const Bench = struct {
    arena: std.heap.ArenaAllocator = .init(testing.allocator),

    fn deinit(bench: *Bench) void {
        bench.arena.deinit();
    }

    fn say(bench: *Bench, scope: Scope, text: []const u8) Error![]const u8 {
        var left = plenty;

        return render(bench.arena.allocator(), scope, text, &left);
    }

    fn expect(bench: *Bench, scope: Scope, cases: []const [2][]const u8) !void {
        for (cases) |case| {
            const text, const expected = case;

            errdefer std.debug.print("text {s}\n", .{text});

            try testing.expectEqualStrings(expected, try bench.say(scope, text));
        }
    }
};

test "a macro is replaced by its name, whatever the case and the space around it" {
    var bench: Bench = .{};
    defer bench.deinit();

    try bench.expect(scene, &.{
        .{ "{{char}} bows to {{user}}.", "Bo bows to Ann." },
        .{ "{{Char}}{{USER}}{{ user }}{{\tchar\n}}", "BoAnnAnnBo" },
        .{ "{{group}}; {{groupNotMuted}}; {{charIfNotGroup}}; {{notChar}}", "Bo, Cy; Bo, Cy; Bo, Cy; Ann, Cy" },
        .{ "a{{newline}}b{{noop}}c", "a\nbc" },
        .{ "", "" },
    });

    // A text without one is not copied.
    const plain = "Nothing to replace.";

    try testing.expectEqual(plain.ptr, (try bench.say(scene, plain)).ptr);
}

test "what is no macro stays as it is written, with the macros in it replaced" {
    var bench: Bench = .{};
    defer bench.deinit();

    try bench.expect(scene, &.{
        .{ "{{getvar::{{char}}_mood}}", "{{getvar::Bo_mood}}" },
        .{ "{{char::x}} {{user x}} {{chars}} {{}} {{ }}", "{{char::x}} {{user x}} {{chars}} {{}} {{ }}" },
        .{ "{{{{char}}}}", "{{Bo}}" },
        .{ "{{{char}}}", "{Bo}" },
        .{ "{{ {{char}} }}", "{{ Bo }}" },
        .{ "{{c{{char}}har}}", "{{cBohar}}" },
        .{ "{{a name that is longer than that of any macro}}", "{{a name that is longer than that of any macro}}" },

        // Braces that close nothing or are not closed.
        .{ "}} {{char}} {{", "}} Bo {{" },
        .{ "Write {{ and {{user}} to open.", "Write {{ and Ann to open." },
        .{ "{\"a\":{\"b\":1}} {char} {{char}", "{\"a\":{\"b\":1}} {char} {{char}" },

        // Only a text that may name them has them.
        .{ "{{description}} {{persona}} {{original}}", "{{description}} {{persona}} {{original}}" },
    });
}

test "braces that are escaped are said" {
    var bench: Bench = .{};
    defer bench.deinit();

    try bench.expect(scene, &.{
        .{ "\\{\\{char\\}\\} is {{char}}", "{{char}} is Bo" },
        .{ "a\\b \\{ {{char}}\\", "a\\b \\{ Bo\\" },
        .{ "{{reverse:\\{\\{ab}}", "ba{{" },
        .{ "\\{\\{{{char}}\\}\\}", "{{Bo}}" },
    });
}

test "what a macro gives is not looked at again, and parts no list" {
    var bench: Bench = .{};
    defer bench.deinit();

    var scope = scene;

    scope.names.char = "{{user}}";
    scope.names.user = "a::b,c}}";

    try bench.expect(scope, &.{
        .{ "{{char}}", "{{user}}" },
        .{ "{{getvar::{{char}}}}", "{{getvar::{{user}}}}" },
        .{ "{{random::{{user}}}}", "a::b,c}}" },
        .{ "{{pick:{{user}},{{user}}}}", "a::b,c}}" },
    });
}

test "a comment is nothing, whatever lies in it" {
    var bench: Bench = .{};
    defer bench.deinit();

    try bench.expect(scene, &.{
        .{ "a{{// a note of {{char}}: x}}b", "ab" },
        .{ "a{{//}}b{{ // c }}", "ab" },
        .{ "a{{comment: x}}{{comment}}{{hidden_key::rain}}b", "ab" },
    });
}

test "a text is reversed by its characters, and line breaks are taken from around a trim" {
    var bench: Bench = .{};
    defer bench.deinit();

    try bench.expect(scene, &.{
        .{ "{{reverse:Привет, 🌧!}}", "!🌧 ,тевирП" },
        .{ "{{reverse::a {{char}}}}", "oB a" },
        .{ "{{reverse}}", "{{reverse}}" },

        .{ "a\r\n\n{{trim}}\n\nb\n", "ab\n" },
        .{ "\n{{trim}}{{newline}}\n{{char}}\n{{trim}}", "Bo" },
        .{ "a \n{{trim}} b", "a  b" },
        // A part of a text is trimmed by itself.
        .{ "a\n{{reverse:{{trim}}b}}", "a\nb" },
    });
}

test "a time is told in the hour of its place, in the ways of SillyTavern" {
    var bench: Bench = .{};
    defer bench.deinit();

    try bench.expect(scene, &.{
        .{ "{{time}} {{date}} {{weekday}} {{isotime}} {{isodate}}", "7:05 PM December 23, 2026 Wednesday 19:05 2026-12-23" },
        .{ "{{datetimeformat DD.MM.YYYY HH:mm:ss}}", "23.12.2026 19:05:07" },
        .{ "{{datetimeformat::ddd, D MMM YY, [at] h a, hh A, H, M, m, s}}", "Wed, 23 Dec 26, at 7 pm, 07 PM, 19, 12, 5, 7" },
        .{ "{{datetimeformat [open YYYY}}", "[open 2026" },
        .{ "{{datetimeformat ]YY[YY]YY[YY}}", "]26YY26[26" },
        .{ "{{datetimeformat}} {{time::UTC+2}}", "{{datetimeformat}} {{time::UTC+2}}" },
    });

    const cases = [_]struct { i64, ?i32, []const u8 }{
        .{ 0, 0, "Thursday, January 1, 1970 12:00 AM" },
        .{ 0, -60, "Thursday, January 1, 1970 12:00 AM" },
        .{ 951_782_400_000, 0, "Tuesday, February 29, 2000 12:00 AM" },
        .{ 951_782_400_000, -1, "Monday, February 28, 2000 11:59 PM" },
        .{ 951_825_600_000, 0, "Tuesday, February 29, 2000 12:00 PM" },
        .{ 951_825_600_000, null, "Tuesday, February 29, 2000 12:00 PM" },
        .{ std.math.minInt(i64), std.math.minInt(i32), "Thursday, January 1, 1970 12:00 AM" },
        .{ std.math.maxInt(i64), std.math.maxInt(i32), "Friday, December 31, 9999 11:59 PM" },
    };

    for (cases) |case| {
        const time, const offset, const expected = case;

        var scope = scene;

        scope.moment.time = time;
        scope.moment.offset = offset;

        try testing.expectEqualStrings(expected, try bench.say(scope, "{{weekday}}, {{date}} {{time}}"));
    }
}

test "one option is drawn of a list, each as often as another, and the options are trimmed" {
    var bench: Bench = .{};
    defer bench.deinit();

    const lists = [_][]const u8{
        "{{random::a :: b::{{char}}}}",
        "{{random: a,b , {{char}} }}",
        "{{random a,b,{{char}}}}",
        "{{pick::a::b::{{char}}}}",
    };

    for (lists) |list| {
        var counts: [3]usize = @splat(0);

        for (0..300) |seed| {
            var scope = scene;

            scope.moment.seed = @intCast(seed);
            scope.settled = @intCast(seed);

            const said = try bench.say(scope, list);

            const drawn: usize = for ([_][]const u8{ "a", "b", "Bo" }, 0..) |option, index| {
                if (std.mem.eql(u8, option, said)) break index;
            } else return error.TestUnexpectedResult;

            counts[drawn] += 1;
        }

        // A hundred of the three hundred would be the share of each.
        for (counts) |count| try testing.expect(count > 70);
    }

    try bench.expect(scene, &.{
        .{ "{{random}} {{random:}} {{pick::}}", "{{random}} {{random:}} {{pick::}}" },
        .{ "{{random:only}} {{random: a\\, b}}", "only a, b" },
        // A comma parts nothing where double colons do.
        .{ "{{random::a, b::a, b}}", "a, b" },
        // What parts the inner list does not part the outer.
        .{ "{{random:{{random::a::a}},{{pick:a,a}}}}", "a" },
        .{ "{{random:,}}", "" },
    });
}

test "what is drawn depends on the seed and on where the text asks, and not on the words around it" {
    var bench: Bench = .{};
    defer bench.deinit();

    // A die of a million sides does not fall alike twice by accident.
    const throws = "{{roll:1000000}} {{roll:1000000}}";
    const first = try bench.say(scene, throws);

    // A corrected typo changes nothing, and neither does a macro that is
    // not drawn.
    try testing.expectStringEndsWith(try bench.say(scene, "Teh {{char}} {{roll:1000000}} and {{roll:1000000}}"), first[std.mem.findScalarLast(u8, first, ' ').?..]);
    try testing.expectEqualStrings(first, try bench.say(scene, throws));

    // The two of one text differ, and so does another element, another
    // definition, and another seed.
    try testing.expect(!std.mem.eql(u8, first[0..std.mem.findScalar(u8, first, ' ').?], first[std.mem.findScalar(u8, first, ' ').? + 1 ..]));

    var elsewhere = scene;
    var other = scene;
    var later = scene;

    elsewhere.place.element = "another text";
    other.place.definition.bytes[15] = 0;
    later.moment.seed += 1;

    for ([_]Scope{ elsewhere, other, later }) |scope| {
        try testing.expect(!std.mem.eql(u8, first, try bench.say(scope, throws)));
    }

    // What is picked stays when the moment passes, and what is random does
    // not.
    const letters = "a,b,c,d,e,f,g,h,i,j,k,l,m,n,o,p,q,r,s,t,u,v,w,x,y,z}}";
    const picked = "{{pick:" ++ letters ++ "{{pick:" ++ letters;
    const random = "{{random:" ++ letters ++ "{{random:" ++ letters;

    try testing.expectEqualStrings(try bench.say(scene, picked), try bench.say(later, picked));
    try testing.expect(!std.mem.eql(u8, try bench.say(scene, random), try bench.say(later, random)));

    // The draws of a release are those of the next.
    try testing.expectEqualStrings("293429 137854", first);
    try testing.expectEqualStrings("hlsa", try bench.say(scene, picked ++ random));
}

test "a throw is read in its forms, and what is none stays" {
    var bench: Bench = .{};
    defer bench.deinit();

    const cases = [_]struct { []const u8, i64, i64 }{
        .{ "{{roll:6}}", 1, 6 },
        .{ "{{roll 1d6}}", 1, 6 },
        .{ "{{roll::D6}}", 1, 6 },
        .{ "{{roll: 2d6 }}", 2, 12 },
        .{ "{{roll:2d6+10}}", 12, 22 },
        .{ "{{roll:1d1-5}}", -4, -4 },
        .{ "{{roll:{{random:2,2}}d1}}", 2, 2 },
        .{ "{{roll:1000d1}}", 1000, 1000 },
        .{ "{{roll:4294967295}}", 1, std.math.maxInt(u32) },
    };

    for (cases) |case| {
        const text, const least, const most = case;

        for (0..40) |seed| {
            var scope = scene;

            scope.moment.seed = @intCast(seed);

            const sum = try std.fmt.parseInt(i64, try bench.say(scope, text), 10);

            try testing.expect(sum >= least and sum <= most);
        }
    }

    for ([_][]const u8{ "", ":0", ":d", ":2d", ":0d6", ":2d0", ":1001d6", ":2d6+", ":2d6+x", ":-6", ":1_0", ":4294967296", ":2d6d6", ":six" }) |given| {
        const text = try std.mem.concat(bench.arena.allocator(), u8, &.{ "{{roll", given, "}}" });

        try testing.expectEqualStrings(text, try bench.say(scene, text));
    }
}

test "a text of a prompt names what the definitions say, and theirs cannot name themselves" {
    var bench: Bench = .{};
    defer bench.deinit();

    const card: Card = .{ .description = "\n{{char}} knows {{user}}. {{description}}", .scenario = "Rain." };

    const members: Members = .{
        .card = .{ .definition = .{ .bytes = @splat(0xca) }, .body = &card },
        .personas = &.{
            .{ .definition = .{ .bytes = @splat(1) }, .user = "Ann", .body = &.{ .description = "{{user}} is early." } },
            .{ .definition = .{ .bytes = @splat(2) }, .user = "Dan", .body = &.{ .description = "{{user}} is late, says {{char}}." } },
        },
    };

    var scope = scene;

    scope.members = &members;
    scope.original = "{{char}}";

    try bench.expect(scope, &.{
        .{ "{{description}}|{{charDescription}}", "\nBo knows Ann. {{description}}|\nBo knows Ann. {{description}}" },
        .{ "a\n{{trim}}{{description}}", "aBo knows Ann. {{description}}" },
        .{ "[{{personality}}{{charPersonality}}] {{scenario}}{{charScenario}}", "[] Rain.Rain." },
        .{ "{{persona}}", "Ann is early.\nDan is late, says Bo." },
        .{ "{{original}}", "{{char}}" },
    });

    // What is read of them counts, though nothing comes of it.
    const mute: Card = .{ .description = "{{// a word}}" };
    const silent: Members = .{ .card = .{ .definition = .{ .bytes = @splat(0xca) }, .body = &mute } };

    scope.members = &silent;

    var left = 2 * mute.description.?.len;

    try testing.expectEqualStrings("", try render(bench.arena.allocator(), scope, "{{description}}{{description}}", &left));
    try testing.expectEqual(0, left);

    // Without a card a member says nothing.
    const none: Members = .{};

    scope.members = &none;

    try bench.expect(scope, &.{.{ "[{{description}}{{persona}}]", "[]" }});
}

test "a macro that lies too deep is text, and one less deep is not" {
    var bench: Bench = .{};
    defer bench.deinit();

    const arena = bench.arena.allocator();

    // The number of the macros around it is odd, and then even.
    for ([_]struct { usize, []const u8 }{ .{ max_depth - 1, "oB" }, .{ max_depth, "{{char}}" } }) |case| {
        const depth, const expected = case;
        const text = try std.mem.concat(arena, u8, &.{ try repeated(arena, "{{reverse:", depth), "{{char}}", try repeated(arena, "}}", depth) });

        try testing.expectEqualStrings(expected, try bench.say(scene, text));
    }
}

test "a text is bounded by all it takes, and not only by what comes of it" {
    var bench: Bench = .{};
    defer bench.deinit();

    const arena = bench.arena.allocator();

    const cases = [_]struct { []const u8, usize }{
        .{ "plain", 5 },
        .{ "{{char}}!", 3 },
        // Once for the text apart and once as it is written.
        .{ "{{reverse:abc}}", 6 },
        // A comment costs nothing, and a die costs one beside its digits.
        .{ "{{// a long comment that nobody reads}}", 0 },
        .{ "{{roll:100d1}}", "100d1".len + 100 + "100".len },
        .{ "{{random::abc::abc}}", 3 },
    };

    for (cases) |case| {
        const text, const len = case;

        errdefer std.debug.print("text {s}\n", .{text});

        var left = len;

        _ = try render(arena, scene, text, &left);

        try testing.expectEqual(0, left);

        if (len != 0) {
            left = len - 1;

            try testing.expectError(error.TooLong, render(arena, scene, text, &left));
        }
    }

    // As many openings as a text may have, and one more, none of them closed.
    const full = try repeated(arena, "{{ ", max_marks);

    try testing.expectEqualStrings(full, try bench.say(scene, full));
    try testing.expectError(error.TooLong, bench.say(scene, try std.mem.concat(arena, u8, &.{ full, "{{" })));
}

test "a throw that is none stays, and what lies in it is replaced once" {
    var bench: Bench = .{};
    defer bench.deinit();

    const arena = bench.arena.allocator();
    const depth = max_depth - 1;
    const before = try repeated(arena, "{{roll: ", depth);
    const after = try repeated(arena, " }}", depth);
    const text = try std.mem.concat(arena, u8, &.{ before, "{{char}}{{//}}", after });

    // Each throw writes all that lies in it. Were that replaced again, the
    // innermost would be so more than thirty thousand times.
    var left = depth * text.len;

    try testing.expectEqualStrings(try std.mem.concat(arena, u8, &.{ before, "Bo", after }), try render(arena, scene, text, &left));
}

test "a long text is read in one pass, whatever is left open in it" {
    var bench: Bench = .{};
    defer bench.deinit();

    const arena = bench.arena.allocator();

    // Were the rest searched anew at each of these, a text would take
    // minutes.
    for ([_][2][]const u8{ .{ "{{datetimeformat:", "[-" }, .{ "{{random:", ",{" }, .{ "{{reverse:", "\\{" } }) |case| {
        const start, const more = case;

        var left = 4 * plenty;

        _ = try render(arena, scene, try std.mem.concat(arena, u8, &.{ start, try repeated(arena, more, plenty / 2), "}}" }), &left);
    }
}

test "a text is asked whether it names a participant" {
    var bench: Bench = .{};
    defer bench.deinit();

    const arena = bench.arena.allocator();

    for ([_][]const u8{ "{{char}}", "a {{ USER }}", "{{random:{{Group}},b}}", "{{notChar}}{{" }) |text| try testing.expect(try namesParticipant(arena, text));
    for ([_][]const u8{ "", "char", "{{char", "{{charm}}", "{{time}}", "\\{\\{char\\}\\}" }) |text| try testing.expect(!try namesParticipant(arena, text));
}

fn repeated(arena: Allocator, text: []const u8, times: usize) Allocator.Error![]const u8 {
    const all = try arena.alloc(u8, text.len * times);

    for (0..times) |index| @memcpy(all[index * text.len ..][0..text.len], text);

    return all;
}

test "arbitrary text is rendered into text, the same each time, or is too long" {
    try testing.fuzz({}, fuzzRender, .{ .corpus = &.{
        protocol.wire.check.seed("{{char}} {{random:a,{{user}}\\,b}} {{roll:2d6+1}} {{pick::a::b}}"),
        protocol.wire.check.seed("{{// {{x}} }}{{reverse:{{time}}}}\\{\\{{{trim}}\n{{datetimeformat [a] YYYY dd}}"),
        protocol.wire.check.seed("{{{{{{description}}{{persona}}}}{{original}}"),
    } });
}

fn fuzzRender(_: void, smith: *testing.Smith) !void {
    var bench: Bench = .{};
    defer bench.deinit();

    var buffer: [512]u8 = undefined;

    const text = buffer[0..smith.slice(&buffer)];

    if (!std.unicode.utf8ValidateSlice(text)) return;

    const card: Card = .{ .description = text };
    const members: Members = .{ .card = .{ .definition = .{ .bytes = @splat(0xca) }, .body = &card } };

    var scope = scene;

    scope.members = &members;
    scope.original = text;

    const said = bench.say(scope, text) catch |err| switch (err) {
        error.TooLong => return,
        error.OutOfMemory => return err,
    };

    try testing.expect(std.unicode.utf8ValidateSlice(said));
    try testing.expectEqualStrings(said, try bench.say(scope, text));
}
