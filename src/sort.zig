//! Puts the rows of an `ORDER BY` in order, in memory.
//!
//! Rows with equal keys stay in the order in which they were added. sqlite3 promises no order for them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Order = std.math.Order;
const Collation = @import("compare.zig").Collation;
const isNull = @import("compare.zig").isNull;
const orderValues = @import("compare.zig").order;
const Select = @import("sql_select.zig").Select;
const Value = @import("record.zig").Value;
const testing = std.testing;

/// How one key of the rows is compared.
pub const Term = struct {
    collation: Collation = .binary,
    is_descending: bool = false,
    /// Where NULL goes, whatever `is_descending` says.
    nulls: @FieldType(Select.OrderTerm, "nulls") = .first,
};

/// Takes rows in any order, and gives them back in the order of their keys.
///
/// With a limit, no more rows than that are in memory at the same time, however many are added.
pub const Sorter = struct {
    gpa: Allocator,
    /// The most rows to give back. null if all of them are.
    limit: ?usize,
    /// Until `finish`, the row that comes last is on top. After it, the rows are in order.
    rows: Heap,
    /// How many rows were added.
    added: u64 = 0,
    /// How many rows `next` gave back.
    returned: usize = 0,

    const Heap = std.PriorityQueue(Row, []const Term, orderReversed);

    /// `terms` has one item for each key, and must stay valid until `deinit`. Without any, the rows come back in the order in which they are added, and nothing is compared.
    pub fn init(gpa: Allocator, terms: []const Term, limit: ?usize) Sorter {
        return .{ .gpa = gpa, .limit = limit, .rows = .initContext(terms) };
    }

    /// Frees all memory.
    pub fn deinit(self: *Sorter) void {
        for (self.rows.items) |row| row.deinit(self.gpa);
        self.rows.deinit(self.gpa);
        self.* = undefined;
    }

    /// Whether a row with these keys is one of the first ones up to the limit, as far as the rows are known.
    /// If not, it never will be, so the rest of the row is not needed.
    pub fn accepts(self: *const Sorter, keys: []const Value) bool {
        const limit = self.limit orelse return true;
        if (self.rows.count() < limit) return true;
        const last = self.rows.peek() orelse return false;
        return orderKeys(self.rows.context, keys, last.values) == .lt;
    }

    /// Whether there are as many rows as the limit. Without terms, `accepts` allows no other row then.
    pub fn isFull(self: *const Sorter) bool {
        return if (self.limit) |limit| self.rows.count() >= limit else false;
    }

    /// Copies a row that `accepts` allows. If there are as many rows as the limit already, the last one is dropped.
    pub fn add(self: *Sorter, keys: []const Value, columns: []const Value) Allocator.Error!void {
        // Before the copy, so that there is never one row more than the limit.
        if (self.rows.count() == self.limit) if (self.rows.pop()) |last| last.deinit(self.gpa);
        const row: Row = try .init(self.gpa, keys, columns, self.added);
        errdefer row.deinit(self.gpa);
        try self.rows.push(self.gpa, row);
        self.added += 1;
    }

    /// Puts the rows in order. After this, only `next` and `deinit` can be called.
    pub fn finish(self: *Sorter) void {
        if (self.rows.context.len == 0) return;
        std.mem.sortUnstable(Row, self.rows.items, self.rows.context, struct {
            fn isBefore(terms: []const Term, a: Row, b: Row) bool {
                return orderRows(terms, a, b) == .lt;
            }
        }.isBefore);
    }

    /// The columns of the next row, or null if there are no more. They are valid until `deinit`.
    pub fn next(self: *Sorter) ?[]const Value {
        return (self.nextWhole() orelse return null)[self.rows.context.len..];
    }

    /// Like `next`, but with the keys before the columns.
    pub fn nextWhole(self: *Sorter) ?[]const Value {
        if (self.returned == self.rows.count()) return null;
        defer self.returned += 1;
        return self.rows.items[self.returned].values;
    }

    fn orderReversed(terms: []const Term, a: Row, b: Row) Order {
        // A heap does not move a row that is equal to the one above it, so each stays where it was added.
        if (terms.len == 0) return .eq;
        return orderRows(terms, b, a);
    }
};

const Row = struct {
    /// The keys, and then the columns.
    values: []const Value,
    /// Holds the texts and blobs of `values`.
    bytes: []const u8,
    /// How many rows were added before this one.
    number: u64,

    fn init(gpa: Allocator, keys: []const Value, columns: []const Value, number: u64) Allocator.Error!Row {
        const values = try gpa.alloc(Value, keys.len + columns.len);
        errdefer gpa.free(values);
        @memcpy(values[0..keys.len], keys);
        @memcpy(values[keys.len..], columns);
        var len: usize = 0;
        for (values) |value| switch (value) {
            // The same long text can be there many times, so the sum may not fit.
            .text, .blob => |content| len = std.math.add(usize, len, content.len) catch return error.OutOfMemory,
            .null, .integer, .real => {},
        };
        const bytes = try gpa.alloc(u8, len);
        var rest = bytes;
        for (values) |*value| switch (value.*) {
            .text, .blob => |*content| {
                const copy = rest[0..content.len];
                @memcpy(copy, content.*);
                content.* = copy;
                rest = rest[copy.len..];
            },
            .null, .integer, .real => {},
        };
        return .{ .values = values, .bytes = bytes, .number = number };
    }

    fn deinit(self: Row, gpa: Allocator) void {
        gpa.free(self.values);
        gpa.free(self.bytes);
    }
};

/// Two rows are never equal.
fn orderRows(terms: []const Term, a: Row, b: Row) Order {
    const by_keys = orderKeys(terms, a.values, b.values);
    return if (by_keys == .eq) std.math.order(a.number, b.number) else by_keys;
}

/// Compares only as many values as there are terms.
pub fn orderKeys(terms: []const Term, a: []const Value, b: []const Value) Order {
    for (terms, a[0..terms.len], b[0..terms.len]) |term, x, y| {
        const by_value = orderValues(x, y, term.collation);
        if (by_value == .eq) continue;
        // NULL is the smallest value, but its place is given on its own.
        const is_reversed = if (isNull(x) or isNull(y)) term.nulls == .last else term.is_descending;
        return if (is_reversed) by_value.invert() else by_value;
    }
    return .eq;
}

/// Sorts rows that have a key for each term and their number as the only column, and checks the numbers. `keys` can have more values than there are terms.
fn expectSorted(expected: []const i64, terms: []const Term, limit: ?usize, keys: []const []const Value) !void {
    var sorter: Sorter = .init(testing.allocator, terms, limit);
    defer sorter.deinit();
    for (keys, 0..) |values, i| {
        const one = values[0..terms.len];
        if (sorter.accepts(one)) try sorter.add(one, &.{.{ .integer = @intCast(i) }});
    }
    sorter.finish();
    for (expected) |number| try testing.expectEqualDeep(@as(?[]const Value, &.{.{ .integer = number }}), sorter.next());
    for (0..2) |_| try testing.expectEqual(null, sorter.next());
}

test "sort: values are in the order of sqlite3, and NULL goes where it is told" {
    const keys = [_][]const Value{ &.{.{ .blob = "" }}, &.{.null}, &.{.{ .text = "a" }}, &.{.{ .integer = 2 }}, &.{.{ .text = "B" }}, &.{.{ .real = 1.5 }}, &.{.{ .real = std.math.nan(f64) }} };
    try expectSorted(&.{ 0, 1, 2, 3, 4, 5, 6 }, &.{}, null, &keys);
    try expectSorted(&.{ 0, 1, 2, 3 }, &.{}, 4, &keys);
    try expectSorted(&.{ 1, 6, 5, 3, 4, 2, 0 }, &.{.{}}, null, &keys);
    try expectSorted(&.{ 5, 3, 4, 2, 0, 1, 6 }, &.{.{ .nulls = .last }}, null, &keys);
    try expectSorted(&.{ 0, 2, 4, 3, 5, 1, 6 }, &.{.{ .is_descending = true, .nulls = .last }}, null, &keys);
    try expectSorted(&.{ 1, 6, 0, 2, 4, 3, 5 }, &.{.{ .is_descending = true }}, null, &keys);
    try expectSorted(&.{ 1, 6, 5, 3, 2, 4, 0 }, &.{.{ .collation = .nocase }}, null, &keys);
}

test "sort: later keys decide between equal ones, and then the order of adding" {
    const one: Value = .{ .integer = 1 };
    const two: Value = .{ .integer = 2 };
    const keys = [_][]const Value{ &.{ two, one }, &.{ one, one }, &.{ one, two }, &.{ .{ .real = 1 }, two }, &.{ two, one } };
    try expectSorted(&.{ 2, 3, 1, 0, 4 }, &.{ .{}, .{ .is_descending = true } }, null, &keys);
    try expectSorted(&.{ 0, 4, 1, 2, 3 }, &.{ .{ .is_descending = true }, .{} }, null, &keys);
    try expectSorted(&.{ 2, 3 }, &.{ .{}, .{ .is_descending = true } }, 2, &keys);
}

test "sort: with a limit, the first rows are the same as without it" {
    var prng: std.Random.DefaultPrng = .init(1);
    const terms = [_]Term{ .{ .is_descending = true, .nulls = .first }, .{} };
    var keys: [100][]const Value = undefined;
    var values: [100][2]Value = undefined;
    for (&keys, &values) |*key, *pair| {
        for (pair) |*value| value.* = if (prng.random().uintLessThan(u8, 5) == 0) .null else .{ .integer = prng.random().uintLessThan(u8, 6) };
        key.* = pair;
    }
    var all: Sorter = .init(testing.allocator, &terms, null);
    defer all.deinit();
    for (keys, 0..) |key, i| try all.add(key, &.{.{ .integer = @intCast(i) }});
    all.finish();
    var expected: [100]i64 = undefined;
    for (&expected) |*number| number.* = all.next().?[0].integer;
    for ([_]usize{ 0, 1, 2, 7, 99, 100, 101, std.math.maxInt(usize) }) |limit| {
        errdefer std.debug.print("limit: {d}\n", .{limit});
        try expectSorted(expected[0..@min(limit, 100)], &terms, limit, &keys);
    }
}

test "sort: with a limit, only that many rows are in memory" {
    var counting: testing.FailingAllocator = .init(testing.allocator, .{ .resize_fail_index = 0 });
    var sorter: Sorter = .init(counting.allocator(), &.{.{ .is_descending = true, .nulls = .last }}, 3);
    defer sorter.deinit();
    // Every row comes before all earlier ones, so each of them is kept for a while.
    const text: [1000]u8 = @splat('x');
    for (0..1000) |i| {
        const keys = [_]Value{.{ .integer = @intCast(i) }};
        try testing.expect(sorter.accepts(&keys));
        try sorter.add(&keys, &.{.{ .text = &text }});
        try testing.expect(counting.allocated_bytes - counting.freed_bytes < 5 * text.len);
    }
    try testing.expect(!sorter.accepts(&.{.{ .integer = 997 }}));
    try testing.expect(sorter.accepts(&.{.{ .integer = 998 }}));
}

test "sort: rows are copied, and running out of memory is reported without a leak" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator) !void {
            var sorter: Sorter = .init(gpa, &.{.{}}, 2);
            defer sorter.deinit();
            var buffer: [2]u8 = undefined;
            for ([_]*const [2]u8{ "cC", "bB", "aA" }) |pair| {
                buffer = pair.*;
                const keys = [_]Value{.{ .text = buffer[0..1] }};
                try testing.expect(sorter.accepts(&keys));
                try sorter.add(&keys, &.{ .{ .blob = buffer[1..2] }, .null, .{ .text = "" } });
            }
            sorter.finish();
            for ([_][]const u8{ "A", "B" }) |blob| {
                try testing.expectEqualDeep(@as(?[]const Value, &.{ .{ .blob = blob }, .null, .{ .text = "" } }), sorter.next());
            }
            try testing.expectEqual(null, sorter.next());
        }
    }.run, .{});
}
