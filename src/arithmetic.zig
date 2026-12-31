//! Computes the arithmetic, bit, and `||` operators on values as sqlite3 3.55 does.
//!
//! Text and blobs count as the number at their start, or as 0 if there is none. The word `inf`
//! counts as infinity. Integers that overflow give a real number, and what has no answer, such as a
//! division by zero, gives NULL.
//!
//! All text is UTF-8, and so are the bytes of blobs that are read as text.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = @import("record.zig").Value;
const convert = @import("convert.zig");
const testing = std.testing;

/// The operators that take one value.
pub const Unary = enum {
    /// `+`, which changes nothing.
    plus,
    /// `-`, which is `0 - value`. So it turns 0.0 into 0.0, but the literal `-0.0` in SQL is a
    /// number with a sign and not this operator.
    minus,
    /// `~`
    bit_not,
};

/// The operators that take two values.
pub const Binary = enum {
    /// `+`
    add,
    /// `-`
    subtract,
    /// `*`
    multiply,
    /// `/`
    divide,
    /// `%`
    remainder,
    /// `&`
    bit_and,
    /// `|`
    bit_or,
    /// `<<`
    shift_left,
    /// `>>`
    shift_right,
    /// `||`
    concat,
};

/// The most bytes that sqlite3 lets a text or blob have, unless it is told another limit.
pub const default_max_len = @import("functions.zig").max_length;

/// The errors of `binary`. Only `||` has any.
pub const Error = Allocator.Error || error{
    /// The text would be longer than the limit. sqlite3 says "string or blob too big".
    TooBig,
};

/// Computes `op value`. Never refuses a value. The result of `.plus` points into `value`.
pub fn unary(op: Unary, value: Value) Value {
    if (isNull(value)) return .null;
    return switch (op) {
        .plus => value,
        .minus => calculate(.subtract, .{ .integer = 0 }, value),
        .bit_not => .{ .integer = ~convert.toInteger(value) },
    };
}

/// Computes `a op b`. `||` makes a new text in `arena`, of at most `max_len` bytes.
pub fn binary(arena: Allocator, op: Binary, a: Value, b: Value, max_len: usize) Error!Value {
    if (isNull(a) or isNull(b)) return .null;
    return switch (op) {
        .add => calculate(.add, a, b),
        .subtract => calculate(.subtract, a, b),
        .multiply => calculate(.multiply, a, b),
        .divide => calculate(.divide, a, b),
        .remainder => calculate(.remainder, a, b),
        .bit_and => .{ .integer = convert.toInteger(a) & convert.toInteger(b) },
        .bit_or => .{ .integer = convert.toInteger(a) | convert.toInteger(b) },
        .shift_left => .{ .integer = shiftLeft(convert.toInteger(a), convert.toInteger(b)) },
        .shift_right => .{ .integer = shiftLeft(convert.toInteger(a), 0 -| convert.toInteger(b)) },
        .concat => .{ .text = try concat(arena, a, b, max_len) },
    };
}

/// NaN counts as NULL, because sqlite3 stores it so.
fn isNull(value: Value) bool {
    return switch (value) {
        .null => true,
        .real => |real| std.math.isNan(real),
        .integer, .text, .blob => false,
    };
}

const Calculation = enum { add, subtract, multiply, divide, remainder };

/// Neither value is NULL.
fn calculate(op: Calculation, a: Value, b: Value) Value {
    const x = number(a);
    const y = number(b);
    if (x == .integer and y == .integer) {
        switch (op) {
            .divide, .remainder => if (y.integer == 0) return .null,
            .add, .subtract, .multiply => {},
        }
        if (calculateIntegers(op, x.integer, y.integer)) |integer| return .{ .integer = integer };
    }
    // Reads text again instead of using `x` and `y`, because only as a real number does `-0` keep its sign.
    const real = calculateReals(op, a, b) orelse return .null;
    return if (std.math.isNan(real)) .null else .{ .real = real };
}

/// The integer or real number that the value counts as.
fn number(value: Value) Value {
    return switch (value) {
        .null => unreachable,
        .integer, .real => value,
        .text, .blob => |bytes| convert.leadingNumber(bytes),
    };
}

/// Returns null if the answer does not fit in 64 bits. `b` is not 0 for a division.
fn calculateIntegers(op: Calculation, a: i64, b: i64) ?i64 {
    return switch (op) {
        .add => std.math.add(i64, a, b) catch null,
        .subtract => std.math.sub(i64, a, b) catch null,
        .multiply => std.math.mul(i64, a, b) catch null,
        .divide => if (a == std.math.minInt(i64) and b == -1) null else @divTrunc(a, b),
        .remainder => remainder(a, b),
    };
}

/// Returns null for a division by zero.
fn calculateReals(op: Calculation, a: Value, b: Value) ?f64 {
    const y = convert.toReal(b);
    return switch (op) {
        .add => convert.toReal(a) + y,
        .subtract => convert.toReal(a) - y,
        .multiply => convert.toReal(a) * y,
        .divide => if (y == 0) null else convert.toReal(a) / y,
        // The remainder is always one of integers. Only its type is real.
        .remainder => {
            const divisor = convert.toInteger(b);
            return if (divisor == 0) null else @floatFromInt(remainder(convert.toInteger(a), divisor));
        },
    };
}

/// Has the sign of `a`. `b` is not 0.
fn remainder(a: i64, b: i64) i64 {
    // The division behind the remainder of the smallest integer and -1 would overflow.
    return if (b == -1) 0 else @rem(a, b);
}

/// Shifts right if `count` is negative. The bits that come in from the left are copies of the sign.
fn shiftLeft(integer: i64, count: i64) i64 {
    if (count >= 64) return 0;
    if (count >= 0) return integer << @intCast(count);
    return integer >> @intCast(@min(@abs(count), 63));
}

fn concat(arena: Allocator, a: Value, b: Value, max_len: usize) Error![]const u8 {
    const first = try textOf(arena, a);
    const second = try textOf(arena, b);
    _ = try joinedLen(first.len, second.len, max_len);
    return std.mem.concat(arena, u8, &.{ first, second });
}

/// The length of the text that `||` makes of two texts with these lengths.
pub fn joinedLen(first: usize, second: usize, max_len: usize) error{TooBig}!usize {
    // Subtracting cannot overflow, even where a usize has 32 bits.
    if (first > max_len or second > max_len - first) return error.TooBig;
    return first + second;
}

/// The text of an operand of `||`, which is not NULL. It points into `arena` or into `value`.
pub fn textOf(arena: Allocator, value: Value) Allocator.Error![]const u8 {
    return switch (value) {
        .null => unreachable,
        .integer, .real => convert.numberText(arena, value),
        .text, .blob => |bytes| bytes,
    };
}

const max = std.math.maxInt(i64);
const min = std.math.minInt(i64);

/// Compares real numbers bit by bit, so that -0.0 and 0.0 differ.
fn expectSame(expected: Value, actual: Value) !void {
    if (expected == .real and actual == .real) {
        return testing.expectEqual(@as(u64, @bitCast(expected.real)), @as(u64, @bitCast(actual.real)));
    }
    try testing.expectEqualDeep(expected, actual);
}

fn expectBinary(expected: Value, op: Binary, a: Value, b: Value) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    errdefer std.debug.print("{any} {t} {any}\n", .{ a, op, b });
    try expectSame(expected, try binary(arena.allocator(), op, a, b, default_max_len));
}

test "arithmetic: integers that overflow give real numbers" {
    for ([_]struct { Binary, i64, i64, Value }{
        .{ .add, max, 0, .{ .integer = max } },
        .{ .add, max, 1, .{ .real = 0x1p63 } },
        .{ .add, min, -1, .{ .real = -0x1p63 } },
        .{ .add, min, max, .{ .integer = -1 } },
        .{ .subtract, min, 1, .{ .real = -0x1p63 } },
        .{ .subtract, -1, min, .{ .integer = max } },
        .{ .subtract, 0, min, .{ .real = 0x1p63 } },
        .{ .multiply, 1 << 62, 2, .{ .real = 0x1p63 } },
        .{ .multiply, 1 << 62, -2, .{ .integer = min } },
        .{ .multiply, min, -1, .{ .real = 0x1p63 } },
        .{ .multiply, -1, min, .{ .real = 0x1p63 } },
        .{ .divide, min, -1, .{ .real = 0x1p63 } },
        .{ .divide, min, 1, .{ .integer = min } },
        .{ .remainder, min, -1, .{ .integer = 0 } },
        .{ .remainder, min, max, .{ .integer = -1 } },
        .{ .remainder, max, min, .{ .integer = max } },
    }) |case| try expectBinary(case[3], case[0], .{ .integer = case[1] }, .{ .integer = case[2] });
}

test "arithmetic: division cuts toward zero, and by zero gives NULL" {
    const inf = std.math.inf(f64);
    for ([_]struct { Binary, Value, Value, Value }{
        .{ .divide, .{ .integer = -7 }, .{ .integer = 2 }, .{ .integer = -3 } },
        .{ .divide, .{ .integer = 7 }, .{ .real = 2 }, .{ .real = 3.5 } },
        .{ .divide, .{ .integer = 7 }, .{ .integer = 0 }, .null },
        .{ .divide, .{ .real = 7 }, .{ .integer = 0 }, .null },
        .{ .divide, .{ .integer = 7 }, .{ .real = -0.0 }, .null },
        .{ .divide, .{ .integer = 7 }, .{ .text = "x" }, .null },
        .{ .remainder, .{ .integer = -7 }, .{ .integer = 3 }, .{ .integer = -1 } },
        .{ .remainder, .{ .integer = 7 }, .{ .integer = -3 }, .{ .integer = 1 } },
        .{ .remainder, .{ .integer = 7 }, .{ .integer = 0 }, .null },
        .{ .remainder, .{ .real = 7.5 }, .{ .integer = 2 }, .{ .real = 1 } },
        // The divisor becomes the integer 0.
        .{ .remainder, .{ .real = 7.5 }, .{ .real = 0.5 }, .null },
        .{ .remainder, .{ .real = -7 }, .{ .integer = 7 }, .{ .real = 0 } },
        .{ .remainder, .{ .real = -inf }, .{ .integer = -1 }, .{ .real = 0 } },
        .{ .remainder, .{ .real = inf }, .{ .integer = 10 }, .{ .real = 7 } },
        // The exponent counts for the type, but not for the value.
        .{ .remainder, .{ .text = "1e2" }, .{ .integer = 7 }, .{ .real = 1 } },
        .{ .subtract, .{ .real = inf }, .{ .real = inf }, .null },
        .{ .multiply, .{ .real = inf }, .{ .integer = 0 }, .null },
    }) |case| try expectBinary(case[3], case[0], case[1], case[2]);
}

test "arithmetic: text and blobs count as the number at their start" {
    for ([_]struct { []const u8, Value }{
        .{ "12abc", .{ .integer = 12 } },
        .{ "0x10", .{ .integer = 0 } },
        .{ "1_000", .{ .integer = 1 } },
        .{ "1e2", .{ .real = 100 } },
        .{ "abc", .{ .integer = 0 } },
        .{ "", .{ .integer = 0 } },
        .{ "9223372036854775807", .{ .integer = max } },
        .{ "9223372036854775808", .{ .real = 0x1p63 } },
    }) |case| {
        const zero: Value = .{ .integer = 0 };
        for ([_]Value{ .{ .text = case[0] }, .{ .blob = case[0] } }) |value| {
            try expectBinary(case[1], .add, value, zero);
            try expectBinary(case[1], .add, zero, value);
        }
    }
    // The sign of a 0 in text counts only if the calculation is one of real numbers.
    try expectBinary(.{ .integer = 0 }, .multiply, .{ .text = "-0" }, .{ .integer = 1 });
    try expectBinary(.{ .real = -0.0 }, .multiply, .{ .text = "-0" }, .{ .real = 1 });
}

test "arithmetic: the word inf counts as infinity, but as 0 where an integer is needed" {
    const infinity: Value = .{ .real = std.math.inf(f64) };
    const inf: Value = .{ .text = "Inf" };
    const seven: Value = .{ .integer = 7 };
    try expectBinary(infinity, .add, inf, .{ .integer = 0 });
    try expectBinary(infinity, .subtract, seven, .{ .blob = "-inf" });
    try expectBinary(.null, .subtract, inf, inf);
    try expectBinary(.{ .real = 0 }, .divide, seven, inf);
    try expectBinary(.{ .real = 0 }, .remainder, inf, seven);
    try expectBinary(.null, .remainder, seven, inf);
    try expectBinary(.{ .integer = 7 }, .bit_or, seven, inf);
    try expectSame(.{ .real = -std.math.inf(f64) }, unary(.minus, inf));
    try expectSame(.{ .integer = -1 }, unary(.bit_not, inf));
}

test "arithmetic: shifts take any count" {
    for ([_]struct { i64, i64, i64, i64 }{
        // The value, the count, and the answers of `<<` and `>>`.
        .{ 1, 0, 1, 1 },
        .{ 1, 1, 2, 0 },
        .{ 1, -1, 0, 2 },
        .{ 1, 63, min, 0 },
        .{ 1, 64, 0, 0 },
        .{ 1, -64, 0, 0 },
        .{ -1, 63, min, -1 },
        .{ -1, 64, 0, -1 },
        .{ -1, -63, -1, min },
        .{ -1, -64, -1, 0 },
        .{ min, max, 0, -1 },
        .{ min, min, -1, 0 },
        .{ max, min, 0, 0 },
    }) |case| {
        const value, const count, const left, const right = case;
        try expectBinary(.{ .integer = left }, .shift_left, .{ .integer = value }, .{ .integer = count });
        try expectBinary(.{ .integer = right }, .shift_right, .{ .integer = value }, .{ .integer = count });
    }
}

test "arithmetic: bit operators turn both sides into integers" {
    try expectBinary(.{ .integer = 4 }, .bit_and, .{ .real = 6.9 }, .{ .text = "12abc" });
    try expectBinary(.{ .integer = 14 }, .bit_or, .{ .real = 6.9 }, .{ .blob = "12abc" });
    // The exponent does not count.
    try expectBinary(.{ .integer = 1 }, .bit_or, .{ .text = "1e2" }, .{ .integer = 0 });
    try expectBinary(.{ .integer = max }, .bit_and, .{ .real = 1e300 }, .{ .integer = -1 });
}

test "arithmetic: unary operators have the answers of sqlite3" {
    for ([_]struct { Unary, Value, Value }{
        .{ .minus, .{ .integer = 5 }, .{ .integer = -5 } },
        .{ .minus, .{ .integer = min }, .{ .real = 0x1p63 } },
        .{ .minus, .{ .real = 0.0 }, .{ .real = 0.0 } },
        .{ .minus, .{ .real = -0.0 }, .{ .real = 0.0 } },
        .{ .minus, .{ .text = "1.5x" }, .{ .real = -1.5 } },
        .{ .minus, .{ .blob = "abc" }, .{ .integer = 0 } },
        .{ .bit_not, .{ .real = 1.9 }, .{ .integer = -2 } },
        .{ .bit_not, .{ .real = 1e300 }, .{ .integer = min } },
        .{ .bit_not, .{ .text = "1e2" }, .{ .integer = -2 } },
        .{ .plus, .{ .text = "12" }, .{ .text = "12" } },
        .{ .plus, .{ .real = -0.0 }, .{ .real = -0.0 } },
    }) |case| {
        errdefer std.debug.print("{t} {any}\n", .{ case[0], case[1] });
        try expectSame(case[2], unary(case[0], case[1]));
    }
}

test "arithmetic: concatenation gives text whatever the types" {
    try expectBinary(.{ .text = "ABC" }, .concat, .{ .blob = "AB" }, .{ .blob = "C" });
    try expectBinary(.{ .text = "a\x00\xff" }, .concat, .{ .text = "a\x00" }, .{ .blob = "\xff" });
    try expectBinary(.{ .text = "-121.0" }, .concat, .{ .integer = -12 }, .{ .real = 1 });
    try expectBinary(.{ .text = "" }, .concat, .{ .text = "" }, .{ .blob = "" });
}

test "arithmetic: concatenation refuses more bytes than the limit" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a: Value = .{ .text = "abc" };
    try expectSame(.{ .text = "abc12" }, try binary(arena.allocator(), .concat, a, .{ .integer = 12 }, 5));
    for ([_]usize{ 4, 2, 0 }) |max_len| {
        try testing.expectError(error.TooBig, binary(arena.allocator(), .concat, a, .{ .integer = 12 }, max_len));
    }
    // NULL is found before the lengths are looked at.
    try expectSame(.null, try binary(arena.allocator(), .concat, a, .null, 0));
}

test "arithmetic: running out of memory is reported" {
    var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    try testing.expectError(error.OutOfMemory, binary(failing.allocator(), .concat, .{ .text = "a" }, .{ .text = "b" }, default_max_len));
}

test "arithmetic: NULL and NaN on either side give NULL" {
    for ([_]Value{ .null, .{ .real = std.math.nan(f64) } }) |nothing| {
        for (std.enums.values(Unary)) |op| try expectSame(.null, unary(op, nothing));
        for (std.enums.values(Binary)) |op| {
            try expectBinary(.null, op, nothing, .{ .integer = 0 });
            try expectBinary(.null, op, .{ .text = "a" }, nothing);
            try expectBinary(.null, op, nothing, nothing);
        }
    }
}
