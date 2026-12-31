//! Finds the rows of a `DISTINCT` that were there before, in memory.
//!
//! Of rows that are equal, the first one counts. sqlite3 promises nothing about which one it gives.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Collation = @import("compare.zig").Collation;
const hashValue = @import("compare.zig").hash;
const orderValues = @import("compare.zig").order;
const Value = @import("record.zig").Value;
const testing = std.testing;

/// The different rows so far. A copy of each of them is in memory.
pub const Set = struct {
    gpa: Allocator,
    /// Owns the copies.
    arena: std.heap.ArenaAllocator,
    rows: Rows = .empty,
    context: Context,

    const Rows = std.HashMapUnmanaged([]const Value, void, Context, std.hash_map.default_max_load_percentage);

    /// `collations` has one item for each value of a row, and must stay valid until `deinit`.
    pub fn init(gpa: Allocator, collations: []const Collation) Set {
        return .{ .gpa = gpa, .arena = .init(gpa), .context = .{ .collations = collations } };
    }

    /// Frees all memory.
    pub fn deinit(self: *Set) void {
        self.rows.deinit(self.gpa);
        self.arena.deinit();
        self.* = undefined;
    }

    /// Returns whether no row that was added before is equal to `row`. Then it is copied. As in `ORDER BY`, NULL is
    /// equal to NULL, and 1 to 1.0.
    ///
    /// After an error, only `deinit` can be called.
    pub fn add(self: *Set, row: []const Value) Allocator.Error!bool {
        const entry = try self.rows.getOrPutContext(self.gpa, row, self.context);
        if (entry.found_existing) return false;
        const arena = self.arena.allocator();
        const copy = try arena.dupe(Value, row);
        for (copy) |*value| switch (value.*) {
            .text, .blob => |*content| content.* = try arena.dupe(u8, content.*),
            .null, .integer, .real => {},
        };
        entry.key_ptr.* = copy;
        return true;
    }
};

const Context = struct {
    collations: []const Collation,

    pub fn hash(self: Context, row: []const Value) u64 {
        var hasher: std.hash.Wyhash = .init(0);
        for (row, self.collations) |value, collation| hashValue(&hasher, value, collation);
        return hasher.final();
    }

    pub fn eql(self: Context, a: []const Value, b: []const Value) bool {
        for (a, b, self.collations) |x, y, collation| if (orderValues(x, y, collation) != .eq) return false;
        return true;
    }
};

/// Adds rows with one value each, and checks which of them are new.
fn expectNew(expected: []const bool, collation: Collation, values: []const Value) !void {
    var set: Set = .init(testing.allocator, &.{collation});
    defer set.deinit();
    for (expected, values) |is_new, value| {
        errdefer std.debug.print("{any} with {t}\n", .{ value, collation });
        try testing.expectEqual(is_new, try set.add(&.{value}));
    }
}

test "distinct: values are the same as in ORDER BY" {
    const values = [_]Value{ .{ .integer = 1 }, .{ .real = 1 }, .{ .text = "1" }, .null, .{ .real = std.math.nan(f64) }, .{ .blob = "1" }, .{ .real = -0.0 }, .{ .integer = 0 }, .{ .real = 1.5 }, .{ .real = 1.5 } };
    try expectNew(&.{ true, false, true, true, false, true, true, false, true, false }, .binary, &values);
}

test "distinct: text is compared with the collation" {
    const values = [_]Value{ .{ .text = "Abc" }, .{ .text = "abc" }, .{ .text = "Abc " }, .{ .text = "Abc" }, .{ .blob = "abc" } };
    try expectNew(&.{ true, true, true, false, true }, .binary, &values);
    try expectNew(&.{ true, false, true, false, true }, .nocase, &values);
    try expectNew(&.{ true, true, false, false, true }, .rtrim, &values);
}

test "distinct: a row is the same only if all of its values are" {
    var set: Set = .init(testing.allocator, &.{ .nocase, .binary });
    defer set.deinit();
    for ([_]struct { bool, [2]Value }{
        .{ true, .{ .{ .text = "a" }, .{ .text = "b" } } },
        .{ false, .{ .{ .text = "A" }, .{ .text = "b" } } },
        .{ true, .{ .{ .text = "a" }, .{ .text = "B" } } },
        .{ true, .{ .{ .text = "ab" }, .{ .text = "" } } },
        .{ true, .{ .{ .text = "" }, .{ .text = "ab" } } },
        .{ true, .{ .null, .{ .text = "b" } } },
        .{ false, .{ .null, .{ .text = "b" } } },
    }) |case| try testing.expectEqual(case[0], try set.add(&case[1]));
}

test "distinct: rows are copied, and running out of memory is reported without a leak" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator) !void {
            var set: Set = .init(gpa, &.{ .binary, .binary });
            defer set.deinit();
            // More rows than the first table of the map holds, so that it has to grow.
            var buffer: [2]u8 = undefined;
            for (0..2) |round| for (0..100) |i| {
                buffer = .{ 'x', @intCast(i) };
                try testing.expectEqual(round == 0, try set.add(&.{ .{ .text = &buffer }, .{ .blob = buffer[1..] } }));
            };
        }
    }.run, .{});
}
