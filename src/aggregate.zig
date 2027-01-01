//! The aggregate functions of SQL, which make one value from the values of many rows, with the answers of sqlite3 3.55.
//!
//! An `Accumulator` takes the arguments of one call again and again. It does not know where they come from, or whether there is a `DISTINCT`.
//!
//! NaN counts as NULL, because sqlite3 stores it so.

const std = @import("std");
const Allocator = std.mem.Allocator;
const compare = @import("compare.zig");
const Collation = compare.Collation;
const convert = @import("convert.zig");
const max_length = @import("functions.zig").max_length;
const Value = @import("record.zig").Value;
const testing = std.testing;

/// The aggregate functions that can be computed. sqlite3 has more, which `resolve.isAggregate` knows.
pub const Function = enum {
    /// How many values are not NULL, or with a `*` or without an argument, how many rows there are.
    count,
    /// NULL if there are no values.
    sum,
    /// Like `sum`, but always a real number, and 0.0 if there are no values.
    total,
    avg,
    min,
    max,
    /// The values as one text, with the second argument before each but the first, or a comma. NULL if there are no values.
    group_concat,

    /// Finds the function that is called `name` in SQL. The case of ASCII letters does not matter. Whether it is an
    /// aggregate function depends on the number of arguments too: with two or more, `min` and `max` are not.
    pub fn find(name: []const u8) ?Function {
        for (std.enums.values(Function)) |function| if (std.ascii.eqlIgnoreCase(name, @tagName(function))) return function;
        return null;
    }

    /// Whether the result is one of the values. Then the columns beside it come from the row with that value.
    pub fn isExtreme(self: Function) bool {
        return self == .min or self == .max;
    }
};

/// The reasons to refuse a result.
pub const ResultError = error{
    /// The sum is an integer that does not fit in 64 bits.
    IntegerOverflow,
    /// The joined text would not be shorter than `functions.max_length`.
    TooBig,
};

/// The state of one call of an aggregate function between two rows.
pub const Accumulator = union(Function) {
    count: i64,
    sum: Sum,
    total: Sum,
    avg: Sum,
    min: Extreme,
    max: Extreme,
    group_concat: Joined,

    /// `collation` matters only for `min` and `max`.
    pub fn init(function: Function, collation: Collation) Accumulator {
        return switch (function) {
            .count => .{ .count = 0 },
            inline .sum, .total, .avg, .group_concat => |tag| @unionInit(Accumulator, @tagName(tag), .{}),
            inline .min, .max => |tag| @unionInit(Accumulator, @tagName(tag), .{ .collation = collation }),
        };
    }

    /// Frees all memory. `gpa` is that of `add`.
    pub fn deinit(self: *Accumulator, gpa: Allocator) void {
        switch (self.*) {
            .count, .sum, .total, .avg => {},
            .min, .max => |*extreme| extreme.bytes.deinit(gpa),
            .group_concat => |*joined| joined.bytes.deinit(gpa),
        }
        self.* = undefined;
    }

    /// Takes the arguments of the call for the next row. Only `count` allows that there are none, and only `group_concat`
    /// allows two.
    ///
    /// Returns whether the result of `min` or `max` is now this argument. Until there is a value that is not NULL, that is
    /// so for each NULL. For the other functions, the answer means nothing.
    ///
    /// `gpa` holds copies of texts and blobs. After an error, only `deinit` can be called.
    pub fn add(self: *Accumulator, gpa: Allocator, arguments: []const Value) Allocator.Error!bool {
        switch (self.*) {
            .count => |*count| {
                // No file has so many rows that this could overflow.
                if (arguments.len == 0 or !compare.isNull(arguments[0])) count.* += 1;
                return false;
            },
            .sum, .total, .avg => |*sum| {
                sum.add(arguments[0]);
                return false;
            },
            .min => |*extreme| return extreme.add(gpa, arguments[0], .lt),
            .max => |*extreme| return extreme.add(gpa, arguments[0], .gt),
            .group_concat => |*joined| {
                try joined.add(gpa, arguments[0], if (arguments.len > 1) arguments[1] else .{ .text = "," });
                return false;
            },
        }
    }

    /// Whether another order of the same values could decide between a result and a refusal. Only a `sum` of integers can be too large on the way and fit again at the end.
    pub fn dependsOnOrder(self: *const Accumulator) bool {
        return self.* == .sum and self.sum.total_size > std.math.maxInt(i64);
    }

    /// The result for all values so far. It is valid until the next `add` or `deinit`.
    pub fn result(self: *const Accumulator) ResultError!Value {
        return switch (self.*) {
            .count => |count| .{ .integer = count },
            .sum => |*sum| {
                if (sum.count == 0) return .null;
                if (sum.real == null) return .{ .integer = sum.integer };
                // A real number that came later makes a real number of the whole sum.
                return if (sum.is_overflow) error.IntegerOverflow else realValue(sum.toReal());
            },
            .total => |*sum| realValue(sum.toReal()),
            .avg => |*sum| if (sum.count == 0) .null else realValue(sum.toReal() / @as(f64, @floatFromInt(sum.count))),
            .min, .max => |*extreme| extreme.best,
            .group_concat => |*joined| {
                if (joined.is_too_big) return error.TooBig;
                return if (joined.has_value) .{ .text = joined.bytes.items } else .null;
            },
        };
    }
};

fn realValue(real: f64) Value {
    return if (std.math.isNan(real)) .null else .{ .real = real };
}

const Sum = struct {
    /// How many values were not NULL.
    count: u64 = 0,
    /// The sum of the values before `real` was there.
    integer: i64 = 0,
    /// The sum of all values. null as long as all of them were integers and `integer` could hold their sum.
    real: ?RealSum = null,
    /// Whether `integer` could not hold the sum, and no real number came after that.
    is_overflow: bool = false,
    /// The sum of all integers without their signs, or the largest number if that is more. As long as an `i64` can hold this, it can hold every sum of some of them.
    total_size: u64 = 0,

    fn add(self: *Sum, value: Value) void {
        const number: Value = switch (value) {
            .null => return,
            .integer => value,
            .real => |real| if (std.math.isNan(real)) return else value,
            // Text counts as an integer only if there is nothing else in it. A blob never does.
            .text => |text| if (convert.wholeInteger(text)) |integer| .{ .integer = integer } else .{ .real = convert.toReal(value) },
            .blob => .{ .real = convert.toReal(value) },
        };
        self.count += 1;
        if (number == .integer) self.total_size +|= @abs(number.integer);
        if (self.real == null) {
            if (number == .integer) {
                if (std.math.add(i64, self.integer, number.integer)) |sum| {
                    self.integer = sum;
                    return;
                } else |_| self.is_overflow = true;
            }
            self.real = .init(self.integer);
        }
        if (number == .integer) return self.real.?.addInteger(number.integer);
        self.real.?.add(number.real);
        self.is_overflow = false;
    }

    fn toReal(self: *const Sum) f64 {
        return if (self.real) |real| real.result() else @floatFromInt(self.integer);
    }
};

/// Adds real numbers and keeps track of what is lost by rounding, as Kahan, Babuska, and Neumaier do it. The operations
/// and their order are those of sqlite3, so that the result has the same bits.
const RealSum = struct {
    sum: f64,
    /// What has to be added to `sum`.
    lost: f64,

    fn init(integer: i64) RealSum {
        const large, const small = split(integer);
        return .{ .sum = large, .lost = small };
    }

    fn add(self: *RealSum, real: f64) void {
        const sum = self.sum + real;
        self.lost += if (@abs(self.sum) > @abs(real)) (self.sum - sum) + real else (real - sum) + self.sum;
        self.sum = sum;
    }

    fn addInteger(self: *RealSum, integer: i64) void {
        const large, const small = split(integer);
        self.add(large);
        if (small != 0) self.add(small);
    }

    /// Two real numbers that are together the integer, because one alone may not hold it.
    fn split(integer: i64) [2]f64 {
        const limit = 1 << 52;
        const small = if (integer > -limit and integer < limit) 0 else @rem(integer, 1 << 14);
        return .{ @floatFromInt(integer - small), @floatFromInt(small) };
    }

    fn result(self: RealSum) f64 {
        // Beside an infinity, `lost` has no meaning.
        return if (std.math.isFinite(self.lost)) self.sum + self.lost else self.sum;
    }
};

const Extreme = struct {
    collation: Collation,
    /// NULL if there was no other value. A text or blob is in `bytes`.
    best: Value = .null,
    bytes: std.ArrayList(u8) = .empty,

    /// Of equal values, the first one stays.
    fn add(self: *Extreme, gpa: Allocator, value: Value, wanted: std.math.Order) Allocator.Error!bool {
        if (compare.isNull(value)) return self.best == .null;
        if (self.best != .null and compare.order(value, self.best, self.collation) != wanted) return false;
        self.best = value;
        switch (self.best) {
            .text, .blob => |*content| {
                self.bytes.clearRetainingCapacity();
                try self.bytes.appendSlice(gpa, content.*);
                content.* = self.bytes.items;
            },
            .null, .integer, .real => {},
        }
        return true;
    }
};

const Joined = struct {
    bytes: std.ArrayList(u8) = .empty,
    /// Whether there was a value that is not NULL. All of them can be empty.
    has_value: bool = false,
    /// Whether the text got too long. Then `bytes` is empty, and stays so. As in sqlite3, this is an error only when the result
    /// is needed.
    is_too_big: bool = false,

    fn add(self: *Joined, gpa: Allocator, value: Value, separator: Value) Allocator.Error!void {
        if (compare.isNull(value)) return;
        // It belongs to the same row as the value after it.
        if (self.has_value) try self.append(gpa, separator);
        self.has_value = true;
        try self.append(gpa, value);
    }

    /// Adds the text of `value`. NULL has none.
    fn append(self: *Joined, gpa: Allocator, value: Value) Allocator.Error!void {
        if (self.is_too_big) return;
        // Only the text of a number needs memory.
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const text = switch (try convert.cast(arena.allocator(), value, .text)) {
            .null => return,
            .text => |text| text,
            .integer, .real, .blob => unreachable,
        };
        // sqlite3 needs one more byte for the NUL at the end.
        if (@as(u64, self.bytes.items.len) + text.len + 1 > max_length) {
            self.bytes.clearAndFree(gpa);
            self.is_too_big = true;
            return;
        }
        try self.bytes.appendSlice(gpa, text);
    }
};

const max_integer = std.math.maxInt(i64);
const infinity = std.math.inf(f64);

/// Compares real numbers bit by bit, so that -0.0 and 0.0 differ.
fn expectResult(expected: ResultError!Value, function: Function, values: []const Value) !void {
    errdefer std.debug.print("{t} of {any}\n", .{ function, values });
    var accumulator: Accumulator = .init(function, .binary);
    defer accumulator.deinit(testing.allocator);
    for (values) |value| _ = try accumulator.add(testing.allocator, &.{value});
    const wanted = expected catch |err| return testing.expectError(err, accumulator.result());
    const actual = try accumulator.result();
    if (wanted == .real and actual == .real) return testing.expectEqual(@as(u64, @bitCast(wanted.real)), @as(u64, @bitCast(actual.real)));
    try testing.expectEqualDeep(wanted, actual);
}

test "aggregate: a function is found by its name in any case" {
    try testing.expectEqual(.count, Function.find("COUNT"));
    try testing.expectEqual(.avg, Function.find("Avg"));
    for ([_][]const u8{ "", "coun", "count ", "string_agg", "abs" }) |name| try testing.expectEqual(null, Function.find(name));
}

test "aggregate: without values, or with only NULL, there is a count and a total" {
    const nan: Value = .{ .real = std.math.nan(f64) };
    for ([_]struct { Function, Value }{
        .{ .count, .{ .integer = 0 } }, .{ .sum, .null }, .{ .total, .{ .real = 0 } }, .{ .avg, .null }, .{ .min, .null }, .{ .max, .null }, .{ .group_concat, .null },
    }) |case| for ([_][]const Value{ &.{}, &.{.null}, &.{ .null, nan, .null } }) |values| try expectResult(case[1], case[0], values);
}

test "aggregate: count takes a call without an argument for every row" {
    var accumulator: Accumulator = .init(.count, .binary);
    for (0..3) |_| _ = try accumulator.add(testing.failing_allocator, &.{});
    try testing.expectEqualDeep(Value{ .integer = 3 }, try accumulator.result());
    try expectResult(.{ .integer = 2 }, .count, &.{ .{ .text = "" }, .null, .{ .integer = 0 } });
}

test "aggregate: a sum is an integer only if every value is one" {
    const one: Value = .{ .integer = 1 };
    for ([_]struct { []const Value, Value }{
        .{ &.{ one, .null, .{ .integer = 2 } }, .{ .integer = 3 } },
        .{ &.{ one, .{ .real = 2 } }, .{ .real = 3 } },
        .{ &.{ .{ .text = "3" }, .{ .text = " 2 " } }, .{ .integer = 5 } },
        .{ &.{ .{ .text = "abc" }, .{ .text = "2" } }, .{ .real = 2 } },
        .{ &.{ one, .{ .text = "2x" } }, .{ .real = 3 } },
        .{ &.{ one, .{ .text = "2.0" } }, .{ .real = 3 } },
        .{ &.{ one, .{ .text = "" } }, .{ .real = 1 } },
        .{ &.{ one, .{ .blob = "2" } }, .{ .real = 3 } },
        .{ &.{.{ .text = "-0.0" }}, .{ .real = 0 } },
        .{ &.{.{ .text = "9223372036854775808" }}, .{ .real = 0x1p63 } },
    }) |case| try expectResult(case[1], .sum, case[0]);
}

test "aggregate: a sum of integers that does not fit is refused, unless a real number follows" {
    const big: Value = .{ .integer = max_integer };
    const one: Value = .{ .integer = 1 };
    const minus_one: Value = .{ .integer = -1 };
    try expectResult(big, .sum, &.{ big, minus_one, one });
    try expectResult(error.IntegerOverflow, .sum, &.{ big, one });
    try expectResult(error.IntegerOverflow, .sum, &.{ big, one, minus_one, .null });
    try expectResult(.{ .real = 0x1p63 }, .sum, &.{ big, one, .{ .text = "a" } });
    try expectResult(.{ .real = 0x1p64 }, .sum, &.{ .{ .real = 0.5 }, big, big });
    try expectResult(.{ .real = 0x1p63 }, .total, &.{ big, one, minus_one });
    try expectResult(.{ .real = 0x1p63 }, .avg, &.{ big, big });
}

test "aggregate: real numbers are added without losing the small ones" {
    const huge: Value = .{ .real = 1e100 };
    const minus_huge: Value = .{ .real = -1e100 };
    const one: Value = .{ .real = 1 };
    for ([_]Function{ .sum, .total }) |function| {
        try expectResult(one, function, &.{ huge, one, minus_huge });
        try expectResult(.{ .real = 9007199254740994 }, function, &.{ .{ .integer = 9007199254740993 }, .{ .real = 0 }, .{ .integer = 1 } });
        try expectResult(.{ .real = infinity }, function, &.{ .{ .real = infinity }, one });
        try expectResult(.{ .real = infinity }, function, &.{ .{ .real = 1e308 }, .{ .real = 1e308 }, .{ .real = -1e308 } });
        try expectResult(.null, function, &.{ .{ .real = infinity }, .{ .real = -infinity } });
    }
    try expectResult(.{ .real = 0.5 }, .avg, &.{ huge, one, minus_huge, one });
}

test "aggregate: min and max keep the first of equal values, and tell when the result changes" {
    const Case = struct { Function, Collation, []const Value, []const bool, Value };
    const one: Value = .{ .integer = 1 };
    for ([_]Case{
        .{ .max, .binary, &.{ one, .{ .real = 1 }, .null }, &.{ true, false, false }, one },
        .{ .min, .binary, &.{ .{ .real = 1 }, one, .{ .integer = 0 } }, &.{ true, false, true }, .{ .integer = 0 } },
        .{ .min, .binary, &.{ .null, .null, .{ .blob = "a" }, .null, .{ .text = "b" } }, &.{ true, true, true, false, true }, .{ .text = "b" } },
        .{ .max, .nocase, &.{ .{ .text = "a" }, .{ .text = "A" }, .{ .text = "long" }, .{ .text = "B" } }, &.{ true, false, true, false }, .{ .text = "long" } },
        .{ .max, .binary, &.{ .{ .text = "a" }, .{ .text = "B" } }, &.{ true, false }, .{ .text = "a" } },
    }) |case| {
        const function, const collation, const values, const changes, const expected = case;
        var accumulator: Accumulator = .init(function, collation);
        defer accumulator.deinit(testing.allocator);
        for (values, changes) |value, is_new| {
            // The value has to be copied.
            var buffer: [8]u8 = undefined;
            var given = value;
            switch (given) {
                .text, .blob => |*content| {
                    @memcpy(buffer[0..content.len], content.*);
                    content.* = buffer[0..content.len];
                },
                .null, .integer, .real => {},
            }
            try testing.expectEqual(is_new, try accumulator.add(testing.allocator, &.{given}));
            buffer = @splat('~');
        }
        try testing.expectEqualDeep(expected, try accumulator.result());
    }
}

/// Joins the first of each two values, with the second one before it.
fn expectJoined(expected: Value, rows: []const [2]Value) !void {
    errdefer std.debug.print("{any}\n", .{rows});
    var accumulator: Accumulator = .init(.group_concat, .binary);
    defer accumulator.deinit(testing.allocator);
    for (rows) |*row| try testing.expect(!try accumulator.add(testing.allocator, row));
    try testing.expectEqualDeep(expected, try accumulator.result());
}

test "aggregate: group_concat joins the texts of the values that are not NULL" {
    const one: Value = .{ .integer = 1 };
    const empty: Value = .{ .text = "" };
    for ([_]struct { []const Value, []const u8 }{
        .{ &.{one}, "1" },
        .{ &.{ .null, .{ .integer = -10 }, .null, .{ .text = "x" }, .{ .real = std.math.nan(f64) } }, "-10,x" },
        .{ &.{ one, .{ .real = 1 }, .{ .real = -0.0 }, .{ .real = 1e300 }, .{ .real = -infinity } }, "1,1.0,0.0,1.0e+300,-Inf" },
        .{ &.{ .{ .blob = "a\x00\xff" }, .{ .text = "\x00b" } }, "a\x00\xff,\x00b" },
        .{ &.{empty}, "" },
        .{ &.{ empty, .{ .blob = "" }, empty }, ",," },
    }) |case| try expectResult(.{ .text = case[1] }, .group_concat, case[0]);
}

test "aggregate: group_concat takes the separator of the row whose value comes after it" {
    const a: Value = .{ .text = "a" };
    const b: Value = .{ .text = "b" };
    const dash: Value = .{ .text = "-" };
    const plus: Value = .{ .text = "+" };
    try expectJoined(.{ .text = "a+b" }, &.{ .{ a, dash }, .{ b, plus } });
    try expectJoined(.{ .text = "a-b" }, &.{ .{ .null, plus }, .{ a, plus }, .{ .null, plus }, .{ b, dash } });
    try expectJoined(.{ .text = "aba" }, &.{ .{ a, dash }, .{ b, .null }, .{ a, .{ .text = "" } } });
    try expectJoined(.{ .text = "a1b1.5a\xff" ++ "b" }, &.{ .{ a, dash }, .{ b, .{ .integer = 1 } }, .{ a, .{ .real = 1.5 } }, .{ b, .{ .blob = "\xff" } } });
    try expectJoined(.null, &.{ .{ .null, dash }, .{ .null, dash } });
}

test "aggregate: group_concat refuses a text over the length limit when the result is needed" {
    // Only the length is looked at, never the bytes.
    const start: [*]const u8 = "";
    const row = [_]Value{ .{ .blob = start[0..max_length] }, .null };
    var accumulator: Accumulator = .init(.group_concat, .binary);
    for (0..2) |_| _ = try accumulator.add(testing.failing_allocator, &row);
    // What comes later does not make it good again.
    _ = try accumulator.add(testing.failing_allocator, &.{.{ .text = "a" }});
    try testing.expectError(error.TooBig, accumulator.result());
    // One byte less is accepted, and gets as far as asking for memory.
    var other: Accumulator = .init(.group_concat, .binary);
    try testing.expectError(error.OutOfMemory, other.add(testing.failing_allocator, &.{.{ .blob = start[0 .. max_length - 1] }}));

    // The separator counts too, and what was joined before is freed.
    var joined: Accumulator = .init(.group_concat, .binary);
    defer joined.deinit(testing.allocator);
    for ([_]Value{ .{ .text = "ab" }, .{ .blob = start[0 .. max_length - 3] } }) |value| _ = try joined.add(testing.allocator, &.{value});
    try testing.expectError(error.TooBig, joined.result());
}

test "aggregate: running out of memory in group_concat is reported without a leak" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator) !void {
            var accumulator: Accumulator = .init(.group_concat, .binary);
            defer accumulator.deinit(gpa);
            for (0..100) |_| _ = try accumulator.add(gpa, &.{ .{ .real = 1.5 }, .{ .integer = 7 } });
            try testing.expectEqual(100 * 3 + 99, (try accumulator.result()).text.len);
        }
    }.run, .{});
}
