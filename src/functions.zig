//! The functions of SQL that work on text, with the answers of sqlite3 3.55.
//!
//! All text is UTF-8, and blobs are read as UTF-8 where a function needs text. Nothing is checked
//! for being valid UTF-8. NaN counts as NULL, because sqlite3 stores it so.
//!
//! sqlite3 does not treat a NUL in the same way everywhere. `length`, `substr`, and the characters
//! to trim end at the first one. The other functions take it as a character like any other.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = @import("record.zig").Value;
const convert = @import("convert.zig");
const testing = std.testing;

/// The longest text or blob that sqlite3 makes, in bytes, unless it was built with another limit.
pub const max_length = 1_000_000_000;

/// The reasons to refuse a call before its arguments are known.
pub const FindError = error{
    /// There is no function with this name.
    UnknownFunction,
    /// There is a function with this name, but it does not take this many arguments.
    WrongArgumentCount,
};

/// The errors of calling a function.
pub const CallError = Allocator.Error || error{
    /// The result would be longer than `max_length`.
    TooBig,
};

/// A function that SQL can call by name.
pub const Function = struct {
    /// In lower case.
    name: []const u8,
    min_arguments: usize,
    max_arguments: usize,
    run: *const Run,

    const Run = fn (arena: Allocator, arguments: []const Value) CallError!Value;

    /// Calls the function. The number of arguments must be one that `find` accepts. The result
    /// points into `arguments`, `arena`, or static memory.
    pub fn call(self: Function, arena: Allocator, arguments: []const Value) CallError!Value {
        std.debug.assert(self.takes(arguments.len));
        return self.run(arena, arguments);
    }

    fn takes(self: Function, argument_count: usize) bool {
        return argument_count >= self.min_arguments and argument_count <= self.max_arguments;
    }
};

/// Every function. No two have the same name.
pub const table = [_]Function{
    .{ .name = "length", .min_arguments = 1, .max_arguments = 1, .run = length },
    .{ .name = "substr", .min_arguments = 2, .max_arguments = 3, .run = substr },
    .{ .name = "upper", .min_arguments = 1, .max_arguments = 1, .run = MapBytes(std.ascii.toUpper).run },
    .{ .name = "lower", .min_arguments = 1, .max_arguments = 1, .run = MapBytes(std.ascii.toLower).run },
    .{ .name = "trim", .min_arguments = 1, .max_arguments = 2, .run = Trim(.{ .start = true, .end = true }).run },
    .{ .name = "ltrim", .min_arguments = 1, .max_arguments = 2, .run = Trim(.{ .start = true, .end = false }).run },
    .{ .name = "rtrim", .min_arguments = 1, .max_arguments = 2, .run = Trim(.{ .start = false, .end = true }).run },
    .{ .name = "replace", .min_arguments = 3, .max_arguments = 3, .run = replace },
    .{ .name = "instr", .min_arguments = 2, .max_arguments = 2, .run = instr },
};

/// Finds the function that a call with `argument_count` arguments means. The case of ASCII letters
/// in `name` does not matter.
pub fn find(name: []const u8, argument_count: usize) FindError!*const Function {
    for (&table) |*function| {
        if (!std.ascii.eqlIgnoreCase(name, function.name)) continue;
        return if (function.takes(argument_count)) function else error.WrongArgumentCount;
    }
    return error.UnknownFunction;
}

/// Counts the characters of text, and the bytes of a blob.
fn length(arena: Allocator, arguments: []const Value) CallError!Value {
    const bytes = try textOf(arena, arguments[0]) orelse return .null;
    return .{ .integer = @intCast(if (arguments[0] == .blob) bytes.len else characterCount(untilNul(bytes), .together)) };
}

/// Takes a part of a text by characters, or of a blob by bytes.
fn substr(arena: Allocator, arguments: []const Value) CallError!Value {
    const start = try integerOf(arena, arguments[1]) orelse return .null;
    const count = if (arguments.len == 3) try integerOf(arena, arguments[2]) orelse return .null else null;
    const is_blob = arguments[0] == .blob;
    const all = try textOf(arena, arguments[0]) orelse return .null;
    const bytes = if (is_blob) all else untilNul(all);

    // The arguments can be near the limits of 64 bits, so calculate with more.
    // sqlite3 counts the length in another way than it finds the place, which shows if the text is not UTF-8.
    const len: i128 = if (is_blob) bytes.len else characterCount(bytes, .apart);
    // Counted from 0. A start of 0 means the place before the first character.
    const place: i128 = if (start < 0) len + start else @as(i128, start) - 1;
    const other = if (count) |given| place + given else len;
    // A negative count takes what comes before the start. Without a count, a start past the end takes nothing.
    const from: usize = @intCast(std.math.clamp(if (count == null) place else @min(place, other), 0, len));
    const to: usize = @intCast(std.math.clamp(@max(place, other), 0, len));
    if (is_blob) return .{ .blob = bytes[from..to] };
    const rest = bytes[characterOffset(bytes, from)..];
    return .{ .text = rest[0..characterOffset(rest, to - from)] };
}

/// Changes the text byte by byte.
fn MapBytes(comptime map: fn (u8) u8) type {
    return struct {
        fn run(arena: Allocator, arguments: []const Value) CallError!Value {
            const text = try textOf(arena, arguments[0]) orelse return .null;
            const out = try arena.alloc(u8, text.len);
            for (out, text) |*to, from| to.* = map(from);
            return .{ .text = out };
        }
    };
}

/// Removes the characters of the second argument from the ends of the first. Without a second
/// argument, removes only spaces, and no other white space.
fn Trim(comptime ends: struct { start: bool, end: bool }) type {
    return struct {
        fn run(arena: Allocator, arguments: []const Value) CallError!Value {
            var text = try textOf(arena, arguments[0]) orelse return .null;
            const set = if (arguments.len == 2) untilNul(try textOf(arena, arguments[1]) orelse return .null) else " ";
            if (ends.start) while (matchInSet(text, set, std.mem.startsWith)) |len| {
                text = text[len..];
            };
            if (ends.end) while (matchInSet(text, set, std.mem.endsWith)) |len| {
                text = text[0 .. text.len - len];
            };
            return .{ .text = text };
        }
    };
}

/// The length of the first character in `set` that `text` has at the end that `matches` looks at.
/// Returns null if there is none.
fn matchInSet(text: []const u8, set: []const u8, comptime matches: fn (type, []const u8, []const u8) bool) ?usize {
    var rest = set;
    while (rest.len > 0) {
        const len = characterLen(rest, .apart);
        if (matches(u8, text, rest[0..len])) return len;
        rest = rest[len..];
    }
    return null;
}

/// Replaces every occurrence of the second argument, from left to right and without overlaps.
fn replace(arena: Allocator, arguments: []const Value) CallError!Value {
    const text = try textOf(arena, arguments[0]) orelse return .null;
    const pattern = try textOf(arena, arguments[1]) orelse return .null;
    // sqlite3 also takes a pattern that starts with a NUL as empty. It looks at the replacement only
    // after this, so NULL does not matter here.
    if (untilNul(pattern).len == 0) return .{ .text = text };
    const replacement = try textOf(arena, arguments[2]) orelse return .null;

    const count: u64 = std.mem.count(u8, text, pattern);
    if (count == 0) return .{ .text = text };
    const len = (text.len - count * pattern.len) +| count *| replacement.len;
    if (len > max_length) return error.TooBig;
    const out = try arena.alloc(u8, @intCast(len));
    _ = std.mem.replace(u8, text, pattern, replacement, out);
    return .{ .text = out };
}

/// Finds the first occurrence of the second argument. Counts from 1, and gives 0 if there is none.
/// Counts bytes if both are blobs, and characters otherwise.
fn instr(arena: Allocator, arguments: []const Value) CallError!Value {
    const by_bytes = arguments[0] == .blob and arguments[1] == .blob;
    var rest = try textOf(arena, arguments[0]) orelse return .null;
    const wanted = try textOf(arena, arguments[1]) orelse return .null;
    var place: i64 = 1;
    while (rest.len >= wanted.len) : (place += 1) {
        if (std.mem.startsWith(u8, rest, wanted)) return .{ .integer = place };
        rest = rest[1..];
        // Unlike in `characterLen`, these bytes belong to the one before them even if that is ASCII.
        if (!by_bytes) while (rest.len > 0 and isContinuation(rest[0])) {
            rest = rest[1..];
        };
    }
    return .{ .integer = 0 };
}

/// The bytes of text and blobs, and the text of numbers. Returns null for NULL.
fn textOf(arena: Allocator, value: Value) Allocator.Error!?[]const u8 {
    return switch (try convert.cast(arena, value, .text)) {
        .null => null,
        .text => |text| text,
        .integer, .real, .blob => unreachable,
    };
}

/// The integer that `CAST` gives. Returns null for NULL.
fn integerOf(arena: Allocator, value: Value) Allocator.Error!?i64 {
    return switch (try convert.cast(arena, value, .integer)) {
        .null => null,
        .integer => |integer| integer,
        .real, .text, .blob => unreachable,
    };
}

fn untilNul(text: []const u8) []const u8 {
    return text[0 .. std.mem.findScalar(u8, text, 0) orelse text.len];
}

/// How to count continuation bytes that have no byte from 0xC0 on before them. sqlite3 does not do
/// it in the same way everywhere. Valid UTF-8 has none.
const Strays = enum {
    /// Each is a character.
    apart,
    /// All that follow each other are one character.
    together,
};

/// The length in bytes of the first character. As in sqlite3, a byte from 0xC0 on takes all the
/// continuation bytes after it, however many there are.
fn characterLen(text: []const u8, strays: Strays) usize {
    const lowest: u8 = switch (strays) {
        .apart => 0xc0,
        .together => 0x80,
    };
    var len: usize = 1;
    if (text[0] >= lowest) {
        while (len < text.len and isContinuation(text[len])) len += 1;
    }
    return len;
}

fn isContinuation(byte: u8) bool {
    return byte & 0xc0 == 0x80;
}

fn characterCount(text: []const u8, strays: Strays) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (count += 1) i += characterLen(text[i..], strays);
    return count;
}

/// Where the character with number `index` starts, counted from 0. Gives the end of `text` if it
/// has no more than `index` characters.
fn characterOffset(text: []const u8, index: usize) usize {
    var offset: usize = 0;
    for (0..index) |_| {
        if (offset == text.len) break;
        offset += characterLen(text[offset..], .together);
    }
    return offset;
}

const min_integer: Value = .{ .integer = std.math.minInt(i64) };
const max_integer: Value = .{ .integer = std.math.maxInt(i64) };

fn expectCall(expected: Value, name: []const u8, arguments: []const Value) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    errdefer std.debug.print("{s} of {any}\n", .{ name, arguments });
    const function = try find(name, arguments.len);
    try testing.expectEqualDeep(expected, try function.call(arena.allocator(), arguments));
}

test "functions: a name is found in any case, and only with the right number of arguments" {
    for ([_]struct { []const u8, usize, usize }{
        .{ "length", 1, 1 },
        .{ "SUBSTR", 2, 3 },
        .{ "Upper", 1, 1 },
        .{ "lower", 1, 1 },
        .{ "trim", 1, 2 },
        .{ "lTrim", 1, 2 },
        .{ "rtrim", 1, 2 },
        .{ "REPLACE", 3, 3 },
        .{ "instr", 2, 2 },
    }) |case| {
        const name, const min, const max = case;
        for (0..6) |count| {
            errdefer std.debug.print("{s} with {d} arguments\n", .{ name, count });
            if (count < min or count > max) {
                try testing.expectError(error.WrongArgumentCount, find(name, count));
            } else {
                try testing.expect(std.ascii.eqlIgnoreCase(name, (try find(name, count)).name));
            }
        }
    }
    for ([_][]const u8{ "", "nope", "length ", " length", "lengt", "length\x00", "lengthé" }) |name| {
        for (0..4) |count| try testing.expectError(error.UnknownFunction, find(name, count));
    }
}

test "functions: length counts characters up to a NUL, and the bytes of a blob" {
    for ([_]struct { Value, i64 }{
        .{ .{ .text = "" }, 0 },
        .{ .{ .text = "aé\u{1f600}" }, 3 },
        .{ .{ .text = "a\x00b" }, 1 },
        .{ .{ .text = "\xf0\x90\x80\x80\x80\x80" }, 1 },
        .{ .{ .text = "\x80\x80a\x80" }, 3 },
        .{ .{ .text = "\xc3" }, 1 },
        .{ .{ .blob = "a\x00é" }, 4 },
        .{ .{ .integer = -12 }, 3 },
        .{ .{ .real = 12.5 }, 4 },
    }) |case| try expectCall(.{ .integer = case[1] }, "length", &.{case[0]});
}

test "functions: substr counts from either end and in either direction" {
    const Case = struct { Value, ?Value, []const u8 };
    for ([_]Case{
        .{ .{ .integer = 2 }, null, "ello" },
        .{ .{ .integer = 0 }, null, "hello" },
        .{ .{ .integer = 6 }, null, "" },
        .{ .{ .integer = -2 }, null, "lo" },
        .{ .{ .integer = -9 }, null, "hello" },
        .{ min_integer, null, "hello" },
        .{ max_integer, null, "" },
        .{ .{ .integer = 0 }, .{ .integer = 2 }, "h" },
        .{ .{ .integer = 0 }, .{ .integer = -2 }, "" },
        .{ .{ .integer = -2 }, .{ .integer = -2 }, "el" },
        .{ .{ .integer = 2 }, .{ .integer = -5 }, "h" },
        .{ .{ .integer = -7 }, .{ .integer = 3 }, "h" },
        .{ .{ .integer = 8 }, .{ .integer = -4 }, "lo" },
        .{ .{ .integer = 3 }, .{ .integer = 0 }, "" },
        .{ min_integer, max_integer, "hell" },
        .{ min_integer, min_integer, "" },
        .{ max_integer, max_integer, "" },
        .{ max_integer, min_integer, "hello" },
        .{ .{ .text = "2abc" }, .{ .real = 2.9 }, "el" },
    }) |case| {
        const start, const count, const expected = case;
        for ([_]Value{ .{ .text = "hello" }, .{ .blob = "hello" } }) |value| {
            const result: Value = if (value == .blob) .{ .blob = expected } else .{ .text = expected };
            if (count) |given| {
                try expectCall(result, "substr", &.{ value, start, given });
            } else {
                try expectCall(result, "substr", &.{ value, start });
            }
        }
    }
    const two: Value = .{ .integer = 2 };
    try expectCall(.{ .text = "é\u{1f600}" }, "substr", &.{ .{ .text = "aé\u{1f600}b" }, two, two });
    try expectCall(.{ .blob = "\xc3\xa9" }, "substr", &.{ .{ .blob = "aé\u{1f600}b" }, two, two });
    try expectCall(.{ .text = "a" }, "substr", &.{ .{ .text = "a\x00b" }, .{ .integer = -1 } });
    // From the start, the two bytes are one character. For the length, they are two.
    try expectCall(.{ .text = "\x80\x80" }, "substr", &.{ .{ .text = "\x80\x80a" }, .{ .integer = 1 }, .{ .integer = 1 } });
    try expectCall(.{ .text = "" }, "substr", &.{ .{ .text = "\x80\x80a" }, .{ .integer = -1 } });
    try expectCall(.{ .text = "23" }, "substr", &.{ .{ .integer = 12345 }, two, two });
    try expectCall(.{ .blob = "" }, "substr", &.{ .{ .blob = "" }, .{ .integer = 1 } });
}

test "functions: upper and lower change only ASCII letters" {
    try expectCall(.{ .text = "AéZ\x00B{" }, "upper", &.{.{ .text = "aéz\x00b{" }});
    try expectCall(.{ .text = "aÉz\x00b[" }, "lower", &.{.{ .text = "AÉZ\x00B[" }});
    try expectCall(.{ .text = "AB" }, "upper", &.{.{ .blob = "ab" }});
    try expectCall(.{ .text = "1.0E+100" }, "upper", &.{.{ .real = 1e100 }});
}

test "functions: trim removes whole characters from the ends it is for" {
    const Case = struct { []const u8, ?[]const u8, [3][]const u8 };
    // The answers are for trim, ltrim and rtrim.
    for ([_]Case{
        .{ "  a b  ", null, .{ "a b", "a b  ", "  a b" } },
        .{ "\ta\n", null, .{ "\ta\n", "\ta\n", "\ta\n" } },
        .{ "   ", null, .{ "", "", "" } },
        .{ "abcba", "ab", .{ "c", "cba", "abc" } },
        .{ "éaé", "é", .{ "a", "aé", "éa" } },
        // è starts with the same byte as é.
        .{ "èaè", "é", .{ "èaè", "èaè", "èaè" } },
        .{ "\xa9\x80a", "\x80\xa9", .{ "a", "a", "\xa9\x80a" } },
        .{ " a ", "", .{ " a ", " a ", " a " } },
        // The characters to trim end at a NUL.
        .{ "ba\x00b", "b\x00a", .{ "a\x00", "a\x00b", "ba\x00" } },
    }) |case| {
        const text, const set, const answers = case;
        for ([_][]const u8{ "trim", "ltrim", "rtrim" }, answers) |name, answer| {
            if (set) |given| {
                try expectCall(.{ .text = answer }, name, &.{ .{ .text = text }, .{ .text = given } });
            } else {
                try expectCall(.{ .text = answer }, name, &.{.{ .text = text }});
            }
        }
    }
}

test "functions: replace goes from left to right, and ignores an empty pattern" {
    for ([_][4][]const u8{
        .{ "abcabc", "b", "xy", "axycaxyc" },
        .{ "aaa", "aa", "b", "ba" },
        .{ "aaaa", "a", "", "" },
        .{ "abc", "", "x", "abc" },
        .{ "abc", "z", "x", "abc" },
        .{ "a\x00b", "\x00", "x", "a\x00b" },
        .{ "a\x00b", "a\x00", "x", "xb" },
    }) |case| {
        try expectCall(.{ .text = case[3] }, "replace", &.{ .{ .text = case[0] }, .{ .text = case[1] }, .{ .text = case[2] } });
    }
    try expectCall(.{ .text = "12" }, "replace", &.{ .{ .integer = 12 }, .{ .text = "" }, .null });
}

test "functions: instr counts characters, and bytes only in two blobs" {
    for ([_]struct { []const u8, []const u8, i64, i64 }{
        .{ "hello", "l", 3, 3 },
        .{ "hello", "", 1, 1 },
        .{ "", "", 1, 1 },
        .{ "", "a", 0, 0 },
        .{ "hello", "lox", 0, 0 },
        .{ "éa", "a", 2, 3 },
        .{ "é", "\xa9", 0, 2 },
        .{ "\xa9a", "\xa9", 1, 1 },
        .{ "a\x80\x80b", "b", 2, 4 },
        .{ "a\x00b", "b", 3, 3 },
    }) |case| {
        const text, const wanted, const by_characters, const by_bytes = case;
        try expectCall(.{ .integer = by_characters }, "instr", &.{ .{ .text = text }, .{ .text = wanted } });
        try expectCall(.{ .integer = by_characters }, "instr", &.{ .{ .blob = text }, .{ .text = wanted } });
        try expectCall(.{ .integer = by_characters }, "instr", &.{ .{ .text = text }, .{ .blob = wanted } });
        try expectCall(.{ .integer = by_bytes }, "instr", &.{ .{ .blob = text }, .{ .blob = wanted } });
    }
}

test "functions: a NULL or NaN argument makes the result NULL" {
    for (&table) |*function| {
        for (function.min_arguments..function.max_arguments + 1) |count| {
            for (0..count) |place| {
                for ([_]Value{ .null, .{ .real = std.math.nan(f64) } }) |missing| {
                    var arguments: [3]Value = @splat(.{ .text = "1" });
                    arguments[place] = missing;
                    try expectCall(.null, function.name, arguments[0..count]);
                }
            }
        }
    }
}

test "functions: a result over the length limit is refused before it is made" {
    const text: Value = .{ .text = &@as([40_000]u8, @splat('a')) };
    try testing.expectError(error.TooBig, (try find("replace", 3)).call(testing.failing_allocator, &.{ text, .{ .text = "a" }, text }));
}
