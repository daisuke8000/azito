//! For a table whose columns were added later, works out from the column defaults the values
//! missing in rows that are older than those columns.
//!
//! Conversions match sqlite3 3.55.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Affinity = @import("create_table.zig").Affinity;
const Column = @import("create_table.zig").Column;
const create_table = @import("create_table.zig");
const real_text = @import("real_text.zig");
const Value = @import("record.zig").Value;
const testing = std.testing;

/// The errors of working out a default.
pub const Error = Allocator.Error || error{
    /// A default that is known only by computing it.
    Unsupported,
};

/// The value of `column` for a row that has none. NULL if there is no `DEFAULT`. Text is UTF-8 and
/// points into `column` or `arena`. This may return an integer even for a REAL column. The caller
/// converts it to a real number, as it does for an integer stored in a row.
pub fn missingValue(arena: Allocator, column: Column) Error!Value {
    const value = switch (column.default orelse return .null) {
        .value => |value| value,
        .expression => return error.Unsupported,
    };
    return switch (column.affinity) {
        .blob => value,
        .text => switch (value) {
            .null, .text, .blob => value,
            .integer => |integer| .{ .text = try std.fmt.allocPrint(arena, "{d}", .{integer}) },
            .real => |real| .{ .text = column.default_digits orelse try real_text.format(arena, real) },
        },
        .integer, .numeric, .real => switch (value) {
            .null, .integer, .blob => value,
            .text => |text| toInteger(parseNumber(text) orelse return value),
            .real => toInteger(value),
        },
    };
}

/// Turns a real number into an integer if that does not change its value.
fn toInteger(value: Value) Value {
    const real = switch (value) {
        .real => |real| real,
        .null, .integer, .text, .blob => return value,
    };
    // sqlite3 keeps -0.0 and the real numbers equal to the largest or smallest integer as real
    // numbers.
    if (!(real > -0x1p63 and real < 0x1p63) or @trunc(real) != real or std.math.isNegativeZero(real)) return value;
    return .{ .integer = @trunc(real) };
}

/// If everything except the surrounding whitespace is a decimal number, returns its value. An
/// integer that fits in 64 bits stays an integer, and anything else becomes a real number.
fn parseNumber(text: []const u8) ?Value {
    const number = std.mem.trim(u8, text, " \t\n\x0b\x0c\r");
    var rest = number;
    if (rest.len > 0 and (rest[0] == '+' or rest[0] == '-')) rest = rest[1..];
    var digit_count = skipDigits(&rest);
    const is_integer = rest.len == 0;
    if (rest.len > 0 and rest[0] == '.') {
        rest = rest[1..];
        digit_count += skipDigits(&rest);
    }
    if (digit_count == 0) return null;
    if (rest.len > 0 and (rest[0] == 'e' or rest[0] == 'E')) {
        rest = rest[1..];
        if (rest.len > 0 and (rest[0] == '+' or rest[0] == '-')) rest = rest[1..];
        if (skipDigits(&rest) == 0) return null;
    }
    if (rest.len > 0) return null;
    if (is_integer) {
        if (std.fmt.parseInt(i64, number, 10)) |integer| return .{ .integer = integer } else |_| {}
    }
    return .{ .real = real_text.parse(number) catch unreachable }; // The form was checked above.
}

/// Skips the leading digits and returns how many there were.
fn skipDigits(rest: *[]const u8) usize {
    const end = for (rest.*, 0..) |byte, i| {
        if (!std.ascii.isDigit(byte)) break i;
    } else rest.len;
    rest.* = rest.*[end..];
    return end;
}

/// The missing value of a column with the type `declared_type` and the default `source`.
fn missingOf(arena: Allocator, declared_type: []const u8, source: []const u8) !Value {
    const sql = try std.fmt.allocPrint(arena, "CREATE TABLE t(a, c {s} DEFAULT {s})", .{ declared_type, source });
    const definition = try create_table.parse(arena, sql) orelse return error.Unreadable;
    return missingValue(arena, definition.columns[1]);
}

test "default_value: numbers follow the affinity of the column" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const real: struct { f64, f64 } = .{ 0x1p63, 123456789012345678901234567890.0 };
    // The answers are the values read after adding the columns with sqlite3 3.55. The order is no
    // type, INTEGER, and TEXT.
    for ([_]struct { []const u8, Value, Value, []const u8 }{
        .{ "0", .{ .integer = 0 }, .{ .integer = 0 }, "0" },
        .{ "-007", .{ .integer = -7 }, .{ .integer = -7 }, "-7" },
        .{ "0x10", .{ .integer = 16 }, .{ .integer = 16 }, "16" },
        .{ "TRUE", .{ .integer = 1 }, .{ .integer = 1 }, "1" },
        .{ "1.50", .{ .real = 1.5 }, .{ .real = 1.5 }, "1.5" },
        .{ "-1_0.25", .{ .real = -10.25 }, .{ .real = -10.25 }, "-10.25" },
        .{ "1.0", .{ .real = 1 }, .{ .integer = 1 }, "1.0" },
        .{ "1e3", .{ .real = 1000 }, .{ .integer = 1000 }, "1000.0" },
        .{ "1e15", .{ .real = 1e15 }, .{ .integer = 1_000_000_000_000_000 }, "1000000000000000.0" },
        .{ "0.0001", .{ .real = 0.0001 }, .{ .real = 0.0001 }, "0.0001" },
        .{ "3.14159265358979", .{ .real = 3.14159265358979 }, .{ .real = 3.14159265358979 }, "3.14159265358979" },
        .{ "-0.1499e42", .{ .real = -0.1499e42 }, .{ .real = -0.1499e42 }, "-1.499e+41" },
        .{ "1e20", .{ .real = 1e20 }, .{ .real = 1e20 }, "1.0e+20" },
        .{ "0.0", .{ .real = 0 }, .{ .integer = 0 }, "0.0" },
        .{ "-0.0", .{ .real = -0.0 }, .{ .real = -0.0 }, "0.0" },
        .{ "1e999", .{ .real = std.math.inf(f64) }, .{ .real = std.math.inf(f64) }, "Inf" },
        .{ "-1e999", .{ .real = -std.math.inf(f64) }, .{ .real = -std.math.inf(f64) }, "-Inf" },
        .{ "9223372036854775807", .{ .integer = std.math.maxInt(i64) }, .{ .integer = std.math.maxInt(i64) }, "9223372036854775807" },
        .{ "09223372036854775808", .{ .real = real[0] }, .{ .real = real[0] }, "09223372036854775808" },
        .{ "-1_23456789012345678901234567890", .{ .real = -real[1] }, .{ .real = -real[1] }, "-123456789012345678901234567890" },
    }) |case| {
        const source, const plain, const integer, const text = case;
        errdefer std.debug.print("default: {s}\n", .{source});
        try expectSame(plain, try missingOf(arena.allocator(), "", source));
        try expectSame(plain, try missingOf(arena.allocator(), "BLOB", source));
        try expectSame(integer, try missingOf(arena.allocator(), "INTEGER", source));
        try expectSame(integer, try missingOf(arena.allocator(), "NUMERIC", source));
        try expectSame(integer, try missingOf(arena.allocator(), "REAL", source));
        try expectSame(.{ .text = text }, try missingOf(arena.allocator(), "TEXT", source));
    }
}

test "default_value: text becomes a number only when all of it is one" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]struct { []const u8, ?Value }{
        .{ "5", .{ .integer = 5 } },
        .{ " \t\n\x0b\x0c\r+5 ", .{ .integer = 5 } },
        .{ "-0", .{ .integer = 0 } },
        .{ "-0.0", .{ .real = -0.0 } },
        .{ "1.50", .{ .real = 1.5 } },
        .{ "5.", .{ .integer = 5 } },
        .{ "+.5E+1", .{ .integer = 5 } },
        .{ "1e-400", .{ .integer = 0 } },
        .{ "1e400", .{ .real = std.math.inf(f64) } },
        .{ "9223372036854775807", .{ .integer = std.math.maxInt(i64) } },
        .{ "-9223372036854775808", .{ .integer = std.math.minInt(i64) } },
        .{ "9223372036854775808", .{ .real = 0x1p63 } },
        .{ "-9223372036854775808.0", .{ .real = -0x1p63 } },
        .{ "9223372036854774784.0", .{ .integer = 9223372036854774784 } },
        .{ "", null },
        .{ " ", null },
        .{ "+", null },
        .{ ".", null },
        .{ "e5", null },
        .{ "5e", null },
        .{ "5e+", null },
        .{ "5x", null },
        .{ "5 5", null },
        .{ "- 5", null },
        .{ "--5", null },
        .{ ".5.", null },
        .{ "0x10", null },
        .{ "1_000", null },
        .{ "inf", null },
        .{ "nan", null },
        .{ "5\u{a0}", null },
    }) |case| {
        const text, const number = case;
        errdefer std.debug.print("text: {s}\n", .{text});
        const source = try std.fmt.allocPrint(arena.allocator(), "'{s}'", .{text});
        for ([_][]const u8{ "INTEGER", "NUMERIC", "REAL" }) |declared_type| {
            try expectSame(number orelse .{ .text = text }, try missingOf(arena.allocator(), declared_type, source));
        }
        for ([_][]const u8{ "", "TEXT", "BLOB" }) |declared_type| {
            try expectSame(.{ .text = text }, try missingOf(arena.allocator(), declared_type, source));
        }
    }
}

test "default_value: NULL, blobs and a missing DEFAULT ignore the affinity" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "", "INTEGER", "TEXT", "BLOB", "REAL", "NUMERIC" }) |declared_type| {
        try expectSame(.null, try missingOf(arena.allocator(), declared_type, "NULL"));
        try expectSame(.{ .blob = "1" }, try missingOf(arena.allocator(), declared_type, "x'31'"));
        try testing.expectError(error.Unsupported, missingOf(arena.allocator(), declared_type, "(1)"));
        try testing.expectError(error.Unsupported, missingOf(arena.allocator(), declared_type, "CURRENT_TIME"));
        try expectSame(.null, try missingValue(arena.allocator(), .{ .name = "c", .declared_type = null, .affinity = .ofType(declared_type) }));
    }
}

/// Compares real numbers bit by bit, so that -0.0 and 0.0 differ.
fn expectSame(expected: Value, actual: Value) !void {
    if (expected == .real and actual == .real) {
        return testing.expectEqual(@as(u64, @bitCast(expected.real)), @as(u64, @bitCast(actual.real)));
    }
    try testing.expectEqualDeep(expected, actual);
}
