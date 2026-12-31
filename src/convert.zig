//! Converts values between types as sqlite3 3.55 does: when a column stores them, and in `CAST`.
//!
//! The two differ. A column converts text only if all of it is a number, and makes a real number an
//! integer only if that keeps its value. `CAST` always gives the type that it names, from as much
//! of the text as it can read.
//!
//! All text is UTF-8, and blobs that `CAST` reads or makes hold UTF-8 too. In a UTF-16 database
//! they would hold UTF-16, so these conversions do not fit the values of one. NaN becomes NULL,
//! because sqlite3 stores it so.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Affinity = @import("create_table.zig").Affinity;
const Value = @import("record.zig").Value;
const real_text = @import("real_text.zig");
const testing = std.testing;

/// The white space that may surround a number.
const whitespace = " \t\n\x0b\x0c\r";

/// Converts `value` as a column with `affinity` does when it stores the value. Never refuses a
/// value: what cannot be converted stays as it is. The result points into `value` or `arena`.
pub fn applyAffinity(arena: Allocator, value: Value, affinity: Affinity) Allocator.Error!Value {
    if (isNan(value)) return .null;
    switch (affinity) {
        .blob => return value,
        .text => return switch (value) {
            .null, .text, .blob => value,
            .integer, .real => .{ .text = try numberText(arena, value) },
        },
        .integer, .numeric, .real => {},
    }
    const number: Value = switch (value) {
        .null, .integer, .blob => value,
        .text => |bytes| wholeNumber(bytes) orelse value,
        // Unlike the same number read from text, this one becomes an integer.
        .real => |real| if (real == -0x1p63) .{ .integer = std.math.minInt(i64) } else exactInteger(real),
    };
    if (affinity == .real and number == .integer) return .{ .real = @floatFromInt(number.integer) };
    return number;
}

/// Converts `value` as `CAST(value AS type)` does, where `target` is `Affinity.ofType` of the type.
/// If no type is written, as in `CAST(1 AS)`, that is the affinity of the empty type `""`. Never
/// refuses a value. The result points into `value` or `arena`.
pub fn cast(arena: Allocator, value: Value, target: Affinity) Allocator.Error!Value {
    if (value == .null or isNan(value)) return .null;
    switch (target) {
        .text => return .{ .text = switch (value) {
            .null => unreachable,
            .text, .blob => |bytes| bytes,
            .integer, .real => try numberText(arena, value),
        } },
        .blob => return .{ .blob = switch (value) {
            .null => unreachable,
            .text, .blob => |bytes| bytes,
            .integer, .real => try numberText(arena, value),
        } },
        .integer => return .{ .integer = toInteger(value) },
        .real => return .{ .real = toReal(value) },
        .numeric => return switch (value) {
            .null => unreachable,
            .integer, .real => value,
            .text, .blob => |bytes| if (readInfinity(bytes)) |infinity|
                .{ .real = infinity }
            else if (Number.read(bytes)) |number|
                number.toNumeric()
            else
                .{ .integer = 0 },
        },
    }
}

/// The integer that `CAST` and the bit operators make from `value`. Drops the fraction, and beyond
/// 64 bits gives the nearest limit. The word `inf` counts as 0 here. `value` must be neither NULL
/// nor NaN.
pub fn toInteger(value: Value) i64 {
    return switch (value) {
        .null => unreachable,
        .integer => |integer| integer,
        .real => |real| std.math.lossyCast(i64, real),
        .text, .blob => |bytes| if (Number.read(bytes)) |number| number.leadingInteger() else 0,
    };
}

/// The real number that `CAST` and arithmetic make from `value`, which must not be NULL.
pub fn toReal(value: Value) f64 {
    return switch (value) {
        .null => unreachable,
        .integer => |integer| @floatFromInt(integer),
        .real => |real| real,
        .text, .blob => |bytes| readInfinity(bytes) orelse if (Number.read(bytes)) |number| number.toReal() else 0,
    };
}

/// The number that arithmetic reads from the start of `text`. Text without a number counts as the
/// integer 0. Unlike `CAST(... AS NUMERIC)`, this keeps a number with a decimal point or an exponent
/// a real number.
pub fn leadingNumber(text: []const u8) Value {
    if (readInfinity(text)) |infinity| return .{ .real = infinity };
    const number = Number.read(text) orelse return .{ .integer = 0 };
    // Before a NUL, sqlite3 reads an integer as a real number.
    if (!number.endsAtNul()) {
        if (number.toInteger()) |integer| return .{ .integer = integer };
    }
    return .{ .real = number.toReal() };
}

/// The text that sqlite3 makes from a number. `value` must be an integer, or a real number other
/// than NaN.
pub fn numberText(arena: Allocator, value: Value) Allocator.Error![]const u8 {
    return switch (value) {
        .integer => |integer| std.fmt.allocPrint(arena, "{d}", .{integer}),
        .real => |real| real_text.format(arena, real),
        .null, .text, .blob => unreachable,
    };
}

/// The number that a numeric column stores for `text`. Returns null if the text has anything
/// but one number and the white space around it. An integer that fits in 64 bits becomes an integer,
/// and so does a real number that equals one. The rest become real numbers.
pub fn wholeNumber(text: []const u8) ?Value {
    const number = Number.read(text) orelse return null;
    const rest = std.mem.trimStart(u8, number.rest, whitespace);
    // sqlite3 ignores a NUL and all that follows.
    const ends_at_nul = number.endsAtNul();
    if (rest.len > 0 and !ends_at_nul) return null;
    if (number.toInteger()) |integer| {
        // Before a NUL, sqlite3 reads an integer as a real number, but `-0` does not become -0.0.
        if (!ends_at_nul or integer == 0) return .{ .integer = integer };
    }
    return exactInteger(number.toReal());
}

/// The integer that `text` is, if there is nothing else in it but white space around the integer. Returns null if it does
/// not fit in 64 bits, or if it is written with a decimal point or an exponent. A NUL ends the text.
pub fn wholeInteger(text: []const u8) ?i64 {
    const number = Number.read(text) orelse return null;
    const rest = std.mem.trimStart(u8, number.rest, whitespace);
    return if (rest.len == 0 or rest[0] == 0) number.toInteger() else null;
}

/// Turns a real number into an integer if that does not change its value. sqlite3 keeps -0.0 and
/// the real numbers equal to the largest or smallest integer as real numbers.
pub fn exactInteger(real: f64) Value {
    if (!(real > -0x1p63 and real < 0x1p63) or @trunc(real) != real or std.math.isNegativeZero(real)) return .{ .real = real };
    return .{ .integer = @trunc(real) };
}

/// The number at the start of a text.
const Number = struct {
    /// The sign, digits, decimal point, and exponent, without white space.
    text: []const u8,
    /// Whether there is neither a decimal point nor an exponent.
    is_integer: bool,
    /// What follows the number.
    rest: []const u8,

    /// Skips leading white space. Returns null if no number follows.
    fn read(source: []const u8) ?Number {
        const text = std.mem.trimStart(u8, source, whitespace);
        const start = skipSign(text, 0);
        const whole_end = skipDigits(text, start);
        var end = whole_end;
        var digit_count = whole_end - start;
        if (end < text.len and text[end] == '.') {
            end = skipDigits(text, whole_end + 1);
            digit_count += end - (whole_end + 1);
        }
        if (digit_count == 0) return null;
        // An `e` without digits is not part of the number.
        if (end < text.len and (text[end] == 'e' or text[end] == 'E')) {
            const exponent = skipSign(text, end + 1);
            const exponent_end = skipDigits(text, exponent);
            if (exponent_end > exponent) end = exponent_end;
        }
        return .{ .text = text[0..end], .is_integer = end == whole_end, .rest = text[end..] };
    }

    /// Whether a NUL follows, possibly after white space.
    fn endsAtNul(self: Number) bool {
        const rest = std.mem.trimStart(u8, self.rest, whitespace);
        return rest.len > 0 and rest[0] == 0;
    }

    /// Returns null if this is not an integer or does not fit in 64 bits.
    fn toInteger(self: Number) ?i64 {
        if (!self.is_integer) return null;
        return std.fmt.parseInt(i64, self.text, 10) catch null;
    }

    /// The digits before the decimal point or exponent. Beyond 64 bits, gives the nearest limit.
    fn leadingInteger(self: Number) i64 {
        const start = skipSign(self.text, 0);
        const negative = self.text[0] == '-';
        var integer: i64 = 0;
        for (self.text[start..skipDigits(self.text, start)]) |byte| {
            const digit = byte - '0';
            integer = if (negative) integer *| 10 -| digit else integer *| 10 +| digit;
        }
        return integer;
    }

    fn toReal(self: Number) f64 {
        return real_text.parse(self.text) catch unreachable; // `read` checked the form.
    }

    /// The value after `CAST(... AS NUMERIC)`. That makes fewer real numbers integers than a column
    /// does: only those of 52 bits with the sign, and -0.0.
    fn toNumeric(self: Number) Value {
        if (self.toInteger()) |integer| return .{ .integer = integer };
        const real = self.toReal();
        if (real >= -0x1p51 and real < 0x1p51 and @trunc(real) == real) return .{ .integer = @trunc(real) };
        return .{ .real = real };
    }
};

/// The infinity that `CAST` and arithmetic read from the word `inf` in any case. A sign and white space may come
/// before it, but only a NUL after it. A column does not know this word.
fn readInfinity(source: []const u8) ?f64 {
    const text = std.mem.trimStart(u8, source, whitespace);
    const word = text[skipSign(text, 0)..];
    if (!std.ascii.startsWithIgnoreCase(word, "inf")) return null;
    if (word.len > 3 and word[3] != 0) return null;
    return if (text[0] == '-') -std.math.inf(f64) else std.math.inf(f64);
}

/// The index after the sign at `start`, or `start` if there is none.
fn skipSign(text: []const u8, start: usize) usize {
    return if (start < text.len and (text[start] == '+' or text[start] == '-')) start + 1 else start;
}

/// The index of the first byte from `start` on that is not a digit.
fn skipDigits(text: []const u8, start: usize) usize {
    for (text[start..], start..) |byte, i| {
        if (!std.ascii.isDigit(byte)) return i;
    }
    return text.len;
}

fn isNan(value: Value) bool {
    return value == .real and std.math.isNan(value.real);
}

/// Compares real numbers bit by bit, so that -0.0 and 0.0 differ.
fn expectSame(expected: Value, actual: Value) !void {
    if (expected == .real and actual == .real) {
        return testing.expectEqual(@as(u64, @bitCast(expected.real)), @as(u64, @bitCast(actual.real)));
    }
    try testing.expectEqualDeep(expected, actual);
}

const max: Value = .{ .integer = std.math.maxInt(i64) };
const min: Value = .{ .integer = std.math.minInt(i64) };

test "convert: a numeric column converts only text that is all number" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // The answers are for an INTEGER or NUMERIC column, and for a REAL column.
    for ([_]struct { []const u8, Value, Value }{
        .{ "12", .{ .integer = 12 }, .{ .real = 12 } },
        .{ " \t+5.0e0\n", .{ .integer = 5 }, .{ .real = 5 } },
        .{ "-0", .{ .integer = 0 }, .{ .real = 0 } },
        .{ "-0\x00", .{ .integer = 0 }, .{ .real = 0 } },
        .{ "-0.0", .{ .real = -0.0 }, .{ .real = -0.0 } },
        .{ "1.5", .{ .real = 1.5 }, .{ .real = 1.5 } },
        .{ "9007199254740993", .{ .integer = 9007199254740993 }, .{ .real = 9007199254740992 } },
        .{ "9007199254740993\x00x", .{ .integer = 9007199254740992 }, .{ .real = 9007199254740992 } },
        .{ "9223372036854775807", max, .{ .real = 0x1p63 } },
        .{ "9223372036854775808", .{ .real = 0x1p63 }, .{ .real = 0x1p63 } },
        .{ "-9223372036854775808.0", .{ .real = -0x1p63 }, .{ .real = -0x1p63 } },
        .{ "12abc", .{ .text = "12abc" }, .{ .text = "12abc" } },
        .{ "1e", .{ .text = "1e" }, .{ .text = "1e" } },
        .{ "1e\x00", .{ .text = "1e\x00" }, .{ .text = "1e\x00" } },
        .{ "\x00", .{ .text = "\x00" }, .{ .text = "\x00" } },
        .{ "", .{ .text = "" }, .{ .text = "" } },
    }) |case| {
        const text, const integer, const real = case;
        errdefer std.debug.print("text: {s}\n", .{text});
        try expectSame(integer, try applyAffinity(arena.allocator(), .{ .text = text }, .integer));
        try expectSame(integer, try applyAffinity(arena.allocator(), .{ .text = text }, .numeric));
        try expectSame(real, try applyAffinity(arena.allocator(), .{ .text = text }, .real));
        try expectSame(.{ .text = text }, try applyAffinity(arena.allocator(), .{ .text = text }, .text));
        try expectSame(.{ .text = text }, try applyAffinity(arena.allocator(), .{ .text = text }, .blob));
    }
}

test "convert: a column converts numbers without changing their value" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]struct { Value, Affinity, Value }{
        .{ .{ .real = 1 }, .integer, .{ .integer = 1 } },
        .{ .{ .real = 1.5 }, .integer, .{ .real = 1.5 } },
        .{ .{ .real = -0.0 }, .numeric, .{ .real = -0.0 } },
        .{ .{ .real = 0x1p63 }, .numeric, .{ .real = 0x1p63 } },
        .{ .{ .real = -0x1p63 }, .numeric, min },
        .{ .{ .real = -0x1p63 }, .real, .{ .real = -0x1p63 } },
        .{ .{ .real = std.math.inf(f64) }, .integer, .{ .real = std.math.inf(f64) } },
        .{ .{ .integer = 1 }, .real, .{ .real = 1 } },
        .{ .{ .integer = 1 }, .text, .{ .text = "1" } },
        .{ .{ .real = -0.0 }, .text, .{ .text = "0.0" } },
        .{ .{ .integer = 1 }, .blob, .{ .integer = 1 } },
    }) |case| {
        errdefer std.debug.print("{any} with {t}\n", .{ case[0], case[1] });
        try expectSame(case[2], try applyAffinity(arena.allocator(), case[0], case[1]));
    }
}

test "convert: CAST reads the number at the start of text and blobs" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // The answers are for INTEGER, REAL and NUMERIC.
    for ([_]struct { []const u8, i64, f64, Value }{
        .{ "12abc", 12, 12, .{ .integer = 12 } },
        .{ "1e3", 1, 1000, .{ .integer = 1000 } },
        .{ "1e+x", 1, 1, .{ .integer = 1 } },
        .{ "1.0", 1, 1, .{ .integer = 1 } },
        .{ " -1.5 x", -1, -1.5, .{ .real = -1.5 } },
        .{ ".5", 0, 0.5, .{ .real = 0.5 } },
        .{ "-0.0", 0, -0.0, .{ .integer = 0 } },
        .{ "-0", 0, -0.0, .{ .integer = 0 } },
        .{ "-", 0, 0, .{ .integer = 0 } },
        .{ "", 0, 0, .{ .integer = 0 } },
        .{ "abc", 0, 0, .{ .integer = 0 } },
        .{ "0x10", 0, 0, .{ .integer = 0 } },
        .{ "9007199254740993\x00", 9007199254740993, 9007199254740992, .{ .integer = 9007199254740993 } },
        .{ "2251799813685247.0", 2251799813685247, 2251799813685247, .{ .integer = 2251799813685247 } },
        .{ "2251799813685248.0", 2251799813685248, 2251799813685248, .{ .real = 2251799813685248 } },
        .{ "-2251799813685248.0", -2251799813685248, -2251799813685248, .{ .integer = -2251799813685248 } },
        .{ "9223372036854775808", std.math.maxInt(i64), 0x1p63, .{ .real = 0x1p63 } },
        .{ "-9223372036854775808", std.math.minInt(i64), -0x1p63, min },
        .{ "-99999999999999999999", std.math.minInt(i64), -1e20, .{ .real = -1e20 } },
    }) |case| {
        const text, const integer, const real, const numeric = case;
        errdefer std.debug.print("text: {s}\n", .{text});
        for ([_]Value{ .{ .text = text }, .{ .blob = text } }) |value| {
            try expectSame(.{ .integer = integer }, try cast(arena.allocator(), value, .integer));
            try expectSame(.{ .real = real }, try cast(arena.allocator(), value, .real));
            try expectSame(numeric, try cast(arena.allocator(), value, .numeric));
        }
    }
}

test "convert: arithmetic keeps the type of the number at the start of text" {
    for ([_]struct { []const u8, Value }{
        .{ "12abc", .{ .integer = 12 } },
        .{ " 12 x", .{ .integer = 12 } },
        .{ "12e", .{ .integer = 12 } },
        .{ "12.", .{ .real = 12 } },
        .{ "1e2", .{ .real = 100 } },
        .{ "-0", .{ .integer = 0 } },
        .{ "-0.0x", .{ .real = -0.0 } },
        .{ "12\x00", .{ .real = 12 } },
        .{ "12 \x00x", .{ .real = 12 } },
        .{ "12x\x00", .{ .integer = 12 } },
        .{ "-0\x00", .{ .real = -0.0 } },
        .{ "9223372036854775807", max },
        .{ "9223372036854775808x", .{ .real = 0x1p63 } },
        .{ "-9223372036854775808", min },
        .{ " +iNF", .{ .real = std.math.inf(f64) } },
        .{ "-Inf\x00x", .{ .real = -std.math.inf(f64) } },
        .{ "Inf ", .{ .integer = 0 } },
        .{ "Infinity", .{ .integer = 0 } },
        .{ "abc", .{ .integer = 0 } },
        .{ "\x00", .{ .integer = 0 } },
        .{ ".", .{ .integer = 0 } },
        .{ "", .{ .integer = 0 } },
    }) |case| {
        errdefer std.debug.print("text: {s}\n", .{case[0]});
        try expectSame(case[1], leadingNumber(case[0]));
    }
}

test "convert: CAST reads the word inf as infinity, but a column does not" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const infinity = std.math.inf(f64);
    for ([_]struct { []const u8, f64 }{
        .{ "Inf", infinity },
        .{ "iNF", infinity },
        .{ " \x0b+inf", infinity },
        .{ "-Inf", -infinity },
        .{ "-Inf\x00x", -infinity },
        .{ "Inf ", 0 },
        .{ "Infinity", 0 },
        .{ "In", 0 },
        .{ "- Inf", 0 },
        .{ "+-Inf", 0 },
        .{ "NaN", 0 },
        .{ "1Inf", 1 },
    }) |case| {
        const text, const real = case;
        errdefer std.debug.print("text: {s}\n", .{text});
        for ([_]Value{ .{ .text = text }, .{ .blob = text } }) |value| {
            try expectSame(.{ .real = real }, try cast(arena.allocator(), value, .real));
            const numeric: Value = if (std.math.isInf(real)) .{ .real = real } else .{ .integer = @trunc(real) };
            try expectSame(numeric, try cast(arena.allocator(), value, .numeric));
            try expectSame(.{ .integer = if (real == 1) 1 else 0 }, try cast(arena.allocator(), value, .integer));
        }
        for ([_]Affinity{ .integer, .numeric, .real }) |affinity| {
            try expectSame(.{ .text = text }, try applyAffinity(arena.allocator(), .{ .text = text }, affinity));
        }
    }
}

test "convert: CAST of numbers gives the named type" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]struct { Value, Affinity, Value }{
        .{ .{ .real = -1.9 }, .integer, .{ .integer = -1 } },
        .{ .{ .real = 9.9e18 }, .integer, max },
        .{ .{ .real = -std.math.inf(f64) }, .integer, min },
        // Unlike text, a real number stays one.
        .{ .{ .real = 1 }, .numeric, .{ .real = 1 } },
        .{ .{ .integer = 1 }, .numeric, .{ .integer = 1 } },
        .{ .{ .integer = 1 }, .real, .{ .real = 1 } },
        .{ .{ .integer = -12 }, .text, .{ .text = "-12" } },
        .{ .{ .real = 1e15 }, .text, .{ .text = "1000000000000000.0" } },
        .{ .{ .real = 1.5 }, .blob, .{ .blob = "1.5" } },
    }) |case| {
        errdefer std.debug.print("{any} to {t}\n", .{ case[0], case[1] });
        try expectSame(case[2], try cast(arena.allocator(), case[0], case[1]));
    }
}

test "convert: NULL and NaN become NULL whatever the type" {
    for (std.enums.values(Affinity)) |affinity| {
        for ([_]Value{ .null, .{ .real = std.math.nan(f64) } }) |value| {
            try expectSame(.null, try applyAffinity(testing.allocator, value, affinity));
            try expectSame(.null, try cast(testing.allocator, value, affinity));
        }
    }
}

test "convert: only text that is an integer and nothing else is a whole integer" {
    for ([_]struct { []const u8, ?i64 }{
        .{ "3", 3 },                      .{ " +3\t", 3 },
        .{ "-0", 0 },                     .{ "3\x004", 3 },
        .{ "3 \x00", 3 },                 .{ "9223372036854775807", std.math.maxInt(i64) },
        .{ "9223372036854775808", null }, .{ "3.0", null },
        .{ "3e0", null },                 .{ "3 4", null },
        .{ "3x", null },                  .{ "0x3", null },
        .{ "inf", null },                 .{ "", null },
    }) |case| try testing.expectEqual(case[1], wholeInteger(case[0]));
}
