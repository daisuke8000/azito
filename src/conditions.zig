//! Collects the conditions that the rows of a statement have to meet: those of the `WHERE`, of each `ON`, and the equalities that a
//! `USING` or a `NATURAL JOIN` stands for.
//!
//! As in sqlite3 3.55, they make one list of what is between the outer `AND`s. First comes the `WHERE`, and then what belongs to each
//! join, in the order of the tables. What belongs to a `LEFT JOIN` only tells which rows of its table match. If none does, the join has
//! one row of NULLs in their place. All other conditions decide whether there is a row at all.
//!
//! If another condition cannot be true for that row of NULLs, as in `a LEFT JOIN b ON a.k = b.k WHERE b.id = 1`, sqlite3 takes the
//! `LEFT JOIN` for an ordinary one. The rows are the same. But then the rowids in the `WHERE` can be looked for, and the order in which the
//! conditions are computed is another one, which shows if one is refused.

const std = @import("std");
const Allocator = std.mem.Allocator;
const resolve = @import("resolve.zig");
const Expression = resolve.Expression;
const testing = std.testing;

/// One of the conditions.
pub const Condition = struct {
    expression: *const Expression,
    /// If the condition belongs to a `LEFT JOIN`, the index in `Query.tables` of the table on the right side of it.
    left_join: ?usize = null,
};

/// What the rows of a statement have to meet.
pub const Conditions = struct {
    list: std.ArrayList(Condition) = .empty,
    /// For each of `Query.tables`, whether there is a row of NULLs if no row of it matches.
    are_left_joined: []const bool,

    /// Takes the conditions of `query`, which has no `RIGHT` or `FULL JOIN`. The result points into `query`, and what is new is owned by
    /// `arena`.
    pub fn init(arena: Allocator, query: *const resolve.Query) Allocator.Error!Conditions {
        const are_left_joined = try arena.alloc(bool, query.tables.len);
        var self: Conditions = .{ .are_left_joined = are_left_joined };
        if (query.where) |*where| try self.add(arena, where);
        // Every `ON` is in this list once.
        var ons = query.ons;
        for (query.tables, are_left_joined, 0..) |*table, *is_left_joined, i| {
            is_left_joined.* = table.join == .left;
            switch (table.condition) {
                .none => {},
                .on => {
                    const on = ons[0];
                    ons = ons[1..];
                    if (!is_left_joined.*) {
                        try self.add(arena, on);
                        continue;
                    }
                    var kept: std.ArrayList(*const Expression) = .empty;
                    var moved: std.ArrayList(*const Expression) = .empty;
                    try resolve.splitOn(arena, on, &kept, &moved);
                    for (kept.items) |condition| try self.list.append(arena, .{ .expression = condition, .left_join = i });
                    for (moved.items) |condition| try self.add(arena, condition);
                },
                .equal => |pairs| for (pairs) |*pair| {
                    const parts = try arena.alloc(Expression, 3);
                    parts[0..2].* = .{ .{ .name = pair.left }, .{ .name = pair.right } };
                    parts[2] = .{ .binary = .{ .operator = .equal, .left = &parts[0], .right = &parts[1] } };
                    try self.list.append(arena, .{ .expression = &parts[2], .left_join = if (is_left_joined.*) i else null });
                },
            }
        }
        // The conditions of a join that is changed here count for the joins after it.
        for (are_left_joined, 0..) |*is_left_joined, table| {
            if (!is_left_joined.*) continue;
            is_left_joined.* = for (self.list.items) |condition| {
                if (condition.left_join == null and leavesOutNulls(condition.expression, table)) break false;
            } else true;
            if (is_left_joined.*) continue;
            for (self.list.items) |*condition| if (condition.left_join == table) {
                condition.left_join = null;
            };
        }
        return self;
    }

    /// Adds the conditions between the outer `AND`s as part of the `WHERE`. sqlite3 looks through a `COLLATE` and an alias for them too.
    pub fn add(self: *Conditions, arena: Allocator, condition: *const Expression) Allocator.Error!void {
        const inner = resolve.withoutCollate(condition);
        if (inner.* != .binary or inner.binary.operator != .@"and") return self.list.append(arena, .{ .expression = condition });
        try self.add(arena, inner.binary.left);
        try self.add(arena, inner.binary.right);
    }
};

/// Whether sqlite3 sees that the condition is not true if all values of the table with this index are NULL.
fn leavesOutNulls(condition: *const Expression, table: usize) bool {
    const inner = resolve.withoutCollate(condition);
    return switch (inner.*) {
        .unary => |*unary| isNullWith(if (unary.operator == .not_null) unary.operand else inner, table),
        .binary => |*binary| isNullWith(if (binary.operator == .is_not and binary.right.* == .null) binary.left else inner, table),
        else => isNullWith(inner, table),
    };
}

/// Whether sqlite3 sees that the value is NULL, or else false, if all values of the table with this index are NULL. It does not look into
/// functions, `CASE`, and `IS`.
///
/// A tree can be deep and this calls itself, so it must not need much of the stack.
fn isNullWith(expression: *const Expression, table: usize) bool {
    const inner = resolve.withoutAlias(expression);
    switch (inner.*) {
        .null, .number, .text, .blob, .variable, .match, .case, .call => return false,
        .name => |*reference| return switch (reference.*) {
            .column => |column| column.table == table,
            .rowid => |index| index == table,
            .merged, .boolean => false,
            .alias => unreachable, // `inner` is what it stands for.
        },
        .unary => |*unary| return switch (unary.operator) {
            .negate, .plus, .bit_not, .not => isNullWith(unary.operand, table),
            .is_null, .not_null => false,
        },
        .binary => |*binary| return switch (binary.operator) {
            // One side can decide alone, as in `NULL AND 0`.
            .@"and", .@"or" => isNullWith(binary.left, table) and isNullWith(binary.right, table),
            .is, .is_not, .arrow, .long_arrow => false,
            .equal, .not_equal, .less, .less_equal, .greater, .greater_equal, .bit_and, .bit_or, .shift_left, .shift_right, .add, .subtract, .multiply, .divide, .remainder, .concat => isNullWith(binary.left, table) or isNullWith(binary.right, table),
        },
        .between => |*between| return isNullWith(between.value, table) or (isNullWith(between.lower, table) and isNullWith(between.upper, table)),
        // Without an item, it is never NULL.
        .in => |*in| return in.items.len > 0 and isNullWith(in.value, table),
        .collate => |*collate| return isNullWith(collate.operand, table),
        .cast => |*cast| return isNullWith(cast.operand, table),
    }
}

/// Writes the conditions of `source`, with the index of the table before those that belong to a `LEFT JOIN`.
fn collectSource(arena: Allocator, source: []const u8) ![]const u8 {
    const sql = "CREATE TABLE t(id INTEGER PRIMARY KEY, k, v)";
    const definition = (try @import("create_table.zig").parse(arena, sql)).?;
    const entry: @import("schema.zig").Entry = .{ .object = .{ .table = .{ .definition = definition } }, .name = "t", .table_name = "t", .root_page = 2, .sql = sql };
    var reader: @import("sql_select.zig").Reader = .init(arena, source);
    const select = (try reader.next()).?;
    const query = try resolve.resolve(arena, &select, &.{entry});
    const conditions: Conditions = try .init(arena, &query);
    var out: std.Io.Writer.Allocating = .init(arena);
    for (conditions.list.items, 0..) |condition, i| {
        if (i > 0) try out.writer.writeAll("; ");
        if (condition.left_join) |table| try out.writer.print("t{d}: ", .{table});
        try out.writer.print("{f}", .{condition.expression});
    }
    return out.written();
}

test "conditions: the WHERE comes first, and then the conditions of each join" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][2][]const u8{
        .{ "", "t x, t y" },
        .{ "c1; (c2 = 1); t1.c1; t1.c2", "t x JOIN t y ON y.k AND y.v WHERE x.k AND x.v = 1" },
        .{ "c1; t1: (rowid = t1.rowid); t1: 0.0; t2.c1", "t x LEFT JOIN t y ON x.id = y.id AND 0.0 JOIN t z ON z.k WHERE x.k" },
        .{ "(c1 = t1.c1); t2: (rowid = t2.rowid); t2: (c1 = t2.c1)", "t x JOIN t y USING (k) LEFT JOIN t z USING (id, k)" },
        .{ "t1: (rowid = t1.rowid); t1: (c1 = t1.c1); t1: (c2 = t1.c2)", "t x NATURAL LEFT JOIN t y" },
        // The name of a column of the result that is a whole condition does not belong to the join.
        .{ "t1: t1.c1; t1: (+((c1 > 0) AND (c2 > 0))); (c1 > 0); (c2 > 0); t2: 1", "t x LEFT JOIN t y ON n AND y.k AND +n LEFT JOIN t z ON 1" },
    }) |case| {
        errdefer std.debug.print("FROM {s}\n", .{case[1]});
        try testing.expectEqualStrings(case[0], try collectSource(arena, try std.fmt.allocPrint(arena, "SELECT x.k > 0 AND x.v > 0 AS n FROM {s}", .{case[1]})));
    }
}

test "conditions: a LEFT JOIN is an ordinary one if another condition leaves out its row of NULLs" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // sqlite3 tells which ones it changes in its `EXPLAIN QUERY PLAN`.
    const left_out = [_][]const u8{
        "y.id = 1",             "y.id",              "y.k NOT NULL",    "y.k + 1 IS NOT NULL",      "(y.k NOT NULL) COLLATE nocase", "y.id = 1 OR y.k = 2", "y.id BETWEEN 1 AND 2", "1 BETWEEN y.id AND y.k",
        "y.id NOT IN (x.k, 2)", "NOT (y.id = x.id)", "1 AND y.v < 'a'", "-CAST(y.id AS TEXT) || 1", "y.k AND 0.0",                   "n",                   "y.k COLLATE nocase",
    };
    const kept = [_][]const u8{
        "y.id IS 1", "y.k ISNULL",   "(y.k NOT NULL) = 1", "y.id = 1 OR x.id = 2",        "NOT (y.id AND x.id)", "1 BETWEEN y.id AND 2", "1 IN (y.id, 2)", "y.id NOT IN ()",
        "abs(y.id)", "y.k LIKE 'a'", "y.id IS TRUE",       "CASE y.id WHEN 1 THEN 1 END", "x.id = 1",            "y.id IS NOT 1",        "1",
    };
    for ([_][]const []const u8{ &left_out, &kept }, [_]bool{ false, true }) |conditions, is_kept| for (conditions) |condition| {
        errdefer std.debug.print("WHERE {s}\n", .{condition});
        const found = try collectSource(arena, try std.fmt.allocPrint(arena, "SELECT y.id > 1 AS n FROM t x LEFT JOIN t y ON x.v WHERE {s}", .{condition}));
        try testing.expectEqual(is_kept, std.mem.endsWith(u8, found, "; t1: c2"));
    };
    for ([_][2][]const u8{
        // The condition of an ordinary join counts, and that of another `LEFT JOIN` does not, unless that one was changed before.
        .{ "c1; (t1.rowid = t2.rowid)", "ON x.k JOIN t z ON y.id = z.id" },
        .{ "t1: c1; t2: (t1.rowid = t2.rowid)", "ON x.k LEFT JOIN t z ON y.id = z.id" },
        .{ "t2.c1; t1: c1; (t1.rowid = t2.rowid)", "ON x.k LEFT JOIN t z ON y.id = z.id WHERE z.k" },
        .{ "t1.c1; c1; t2: (t1.rowid = t2.rowid)", "ON x.k LEFT JOIN t z ON y.id = z.id WHERE y.k" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[1]});
        try testing.expectEqualStrings(case[0], try collectSource(arena, try std.fmt.allocPrint(arena, "SELECT 1 FROM t x LEFT JOIN t y {s}", .{case[1]})));
    }
}
