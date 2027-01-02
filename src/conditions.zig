//! Collects the conditions that the rows of a statement have to meet: those of the `WHERE`, of each `ON`, and the equalities that a
//! `USING` or a `NATURAL JOIN` stands for.
//!
//! As in sqlite3 3.55, they make one list of what is between the outer `AND`s. First comes the `WHERE`, and then what belongs to each
//! join, in the order of the tables. What belongs to an outer join, which is a `LEFT`, `RIGHT`, or `FULL JOIN`, only tells which rows of its
//! table match. A `LEFT JOIN` has one row of NULLs in the place of its table if none does. A `RIGHT JOIN` gives each row of its table that never
//! matched with NULLs in the place of all tables before it, and a `FULL JOIN` does both. All other conditions decide whether there is a row at all.
//!
//! The `WHERE` of a `SELECT` in the `FROM` whose tables take its place comes before the one of the statement. On the right side of a `LEFT JOIN`, it belongs to that join.
//!
//! If another condition cannot be true for that row of NULLs, as in `a LEFT JOIN b ON a.k = b.k WHERE b.id = 1`, sqlite3 takes the
//! `LEFT JOIN` for an ordinary one. The rows are the same. But then the rowids in the `WHERE` can be looked for, and the order in which the
//! conditions are computed is another one, which shows if one is refused. In the same way, if the `WHERE` cannot be true for the NULLs of a table,
//! no `RIGHT JOIN` after it gives the rows that never matched. A `FULL JOIN` can lose one of its two sides or both.

const std = @import("std");
const Allocator = std.mem.Allocator;
const resolve = @import("resolve.zig");
const Expression = resolve.Expression;
const testing = std.testing;

/// One of the conditions.
pub const Condition = struct {
    expression: *const Expression,
    /// The join that the condition belongs to. null if it counts as part of the `WHERE`. Without a `RIGHT` or `FULL JOIN`, that is so for
    /// each condition of an ordinary join.
    on: ?On = null,

    /// Where a condition was written.
    pub const On = struct {
        /// The index in `Query.tables` of the table on the right side of the join.
        table: usize,
        /// Whether it is an outer join.
        is_outer: bool,
    };
};

/// Which rows a join gives besides those that match. An ordinary join gives none.
pub const Outer = struct {
    /// Whether there is a row of NULLs in the place of the table if no row of it matches.
    is_left: bool,
    /// Whether the rows of the table that never matched are given, with NULLs in the place of all tables before it.
    is_right: bool,
};

/// What the rows of a statement have to meet.
pub const Conditions = struct {
    list: std.ArrayList(Condition) = .empty,
    /// How each of `Query.tables` is joined with those before it.
    joins: []const Outer,
    /// The index of the last table whose join has `is_right`. null if there is none.
    last_right: ?usize,

    /// Takes the conditions of `query`. The result points into `query`, and what is new is owned by `arena`.
    pub fn init(arena: Allocator, query: *const resolve.Query) Allocator.Error!Conditions {
        const joins = try arena.alloc(Outer, query.tables.len);
        var self: Conditions = .{ .joins = joins, .last_right = null };
        for (query.inner_wheres) |where| try self.add(arena, where);
        if (query.where) |*where| try self.add(arena, where);
        // Every `ON` is in this list once.
        var ons = query.ons;
        for (query.written_places) |i| {
            const table = &query.tables[i];
            const join = &joins[i];
            join.* = switch (table.join) {
                .inner, .cross => .{ .is_left = false, .is_right = false },
                .left => .{ .is_left = true, .is_right = false },
                .right => .{ .is_left = false, .is_right = true },
                .full => .{ .is_left = true, .is_right = true },
            };
            const on: Condition.On = .{ .table = i, .is_outer = join.is_left or join.is_right };
            for (table.inner_where) |where| {
                var parts: std.ArrayList(*const Expression) = .empty;
                try resolve.splitOn(arena, where, &parts, &parts);
                for (parts.items) |part| try self.list.append(arena, .{ .expression = part, .on = on });
            }
            switch (table.condition) {
                .none => {},
                .on => {
                    const condition = ons[0];
                    ons = ons[1..];
                    if (!on.is_outer) {
                        try self.addOn(arena, condition, on);
                        continue;
                    }
                    var kept: std.ArrayList(*const Expression) = .empty;
                    var moved: std.ArrayList(*const Expression) = .empty;
                    try resolve.splitOn(arena, condition, &kept, &moved);
                    for (kept.items) |part| try self.list.append(arena, .{ .expression = part, .on = on });
                    for (moved.items) |part| try self.add(arena, part);
                },
                .equal => |pairs| for (pairs) |*pair| {
                    const parts = try arena.alloc(Expression, 3);
                    parts[0..2].* = .{ .{ .name = pair.left }, .{ .name = pair.right } };
                    parts[2] = .{ .binary = .{ .operator = .equal, .left = &parts[0], .right = &parts[1] } };
                    try self.list.append(arena, .{ .expression = &parts[2], .on = on });
                },
            }
        }
        self.last_right = lastRight(joins);
        // A join that is changed here counts for the ones after it.
        for (joins, 0..) |*join, table| {
            const is_before_right = if (self.last_right) |last| table < last else false;
            if (!join.is_left and !is_before_right) continue;
            if (!self.leavesOutNullsOf(table, is_before_right)) continue;
            if (join.is_left) {
                join.is_left = false;
                if (!join.is_right) self.makeOrdinary(table);
            }
            if (!is_before_right) continue;
            for (joins[table + 1 ..], table + 1..) |*later, i| {
                if (!later.is_right) continue;
                later.is_right = false;
                if (!later.is_left) self.makeOrdinary(i);
            }
            self.last_right = lastRight(joins);
        }
        // Now it does not matter any more which ordinary join a condition belongs to.
        if (self.last_right == null) for (self.list.items) |*condition| {
            if (condition.on) |on| if (!on.is_outer) {
                condition.on = null;
            };
        };
        return self;
    }

    /// Adds the conditions between the outer `AND`s as part of the `WHERE`. sqlite3 looks through a `COLLATE` and an alias for them too.
    pub fn add(self: *Conditions, arena: Allocator, condition: *const Expression) Allocator.Error!void {
        const inner = resolve.withoutCollate(condition);
        if (inner.* != .binary or inner.binary.operator != .@"and") return self.list.append(arena, .{ .expression = condition });
        try self.add(arena, inner.binary.left);
        try self.add(arena, inner.binary.right);
    }

    /// Adds the conditions of the `ON` of an ordinary join, in the order in which they are written. Those that are only the name of a column of
    /// the result count as part of the `WHERE`.
    fn addOn(self: *Conditions, arena: Allocator, condition: *const Expression, on: Condition.On) Allocator.Error!void {
        var inner = condition;
        while (inner.* == .collate) inner = inner.collate.operand;
        if (inner.* == .name and inner.name == .alias) return self.add(arena, condition);
        if (inner.* != .binary or inner.binary.operator != .@"and") return self.list.append(arena, .{ .expression = condition, .on = on });
        try self.addOn(arena, inner.binary.left, on);
        try self.addOn(arena, inner.binary.right, on);
    }

    fn lastRight(joins: []const Outer) ?usize {
        var i = joins.len;
        while (i > 0) {
            i -= 1;
            if (joins[i].is_right) return i;
        }
        return null;
    }

    /// Whether a condition that is not one of an outer join is never true if all values of the table with this index are NULL. If there is a
    /// `RIGHT JOIN` after the table, sqlite3 looks only at the `WHERE`.
    fn leavesOutNullsOf(self: *const Conditions, table: usize, is_before_right: bool) bool {
        for (self.list.items) |condition| {
            if (condition.on) |on| if (on.is_outer or is_before_right) continue;
            if (leavesOutNulls(condition.expression, table)) return true;
        }
        return false;
    }

    /// Changes the conditions of the outer join of this table into those of an ordinary one.
    fn makeOrdinary(self: *Conditions, table: usize) void {
        for (self.list.items) |*condition| if (condition.on) |*on| {
            if (on.table == table) on.is_outer = false;
        };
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
            .derived => |derived| (if (derived.presence) |*presence| presence.table == table else false) or isNullWith(derived.expression, table),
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

/// Writes the conditions of `source`, with the index of the table before those that belong to a join. If that is an ordinary one, it is in
/// parentheses.
fn collectSource(arena: Allocator, source: []const u8) ![]const u8 {
    const conditions = try collect(arena, source);
    var out: std.Io.Writer.Allocating = .init(arena);
    for (conditions.list.items, 0..) |condition, i| {
        if (i > 0) try out.writer.writeAll("; ");
        if (condition.on) |on| try out.writer.print("{s}t{d}{s}: ", .{ if (on.is_outer) "" else "(", on.table, if (on.is_outer) "" else ")" });
        try out.writer.print("{f}", .{condition.expression});
    }
    return out.written();
}

fn collect(arena: Allocator, source: []const u8) !Conditions {
    const sql = "CREATE TABLE t(id INTEGER PRIMARY KEY, k, v)";
    const definition = (try @import("create_table.zig").parse(arena, sql)).?;
    const entry: @import("schema.zig").Entry = .{ .object = .{ .table = .{ .definition = definition } }, .name = "t", .table_name = "t", .root_page = 2, .sql = sql };
    var reader: @import("sql_select.zig").Reader = .init(arena, source);
    const select = (try reader.next()).?;
    // In the arena, because the conditions point into it.
    const query = try arena.create(resolve.Query);
    query.* = try resolve.resolve(arena, &select, &.{entry});
    return .init(arena, query);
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

test "conditions: with a RIGHT JOIN, the conditions of ordinary joins are not part of the WHERE" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][2][]const u8{
        .{ "t1: c1", "RIGHT JOIN t y ON x.k" },
        .{ "(c2 IS NOT 1); (t1): c1; (t1): t1.c1; t2: t2.c1", "JOIN t y ON x.k AND y.k RIGHT JOIN t z ON z.k WHERE x.v IS NOT 1" },
        .{ "t1: (c1 = t1.c1); (t2): (coalesce(c1, t1.c1) = t2.c1)", "FULL JOIN t y USING (k) JOIN t z USING (k)" },
        // The name of a column of the result that is a whole condition is, also if that is in the middle.
        .{ "(t1): c1; (rowid IS 1); (t1): (+(rowid IS 1)); t2: 1", "JOIN t y ON x.k AND n AND +n RIGHT JOIN t z ON 1" },
        .{ "t1: c1; (rowid IS 1)", "FULL JOIN t y ON n AND x.k" },
        // If sqlite3 takes the `RIGHT JOIN` for an ordinary one, they are again.
        .{ "c2; c1; t1.c1; t2.c1", "JOIN t y ON x.k AND y.k RIGHT JOIN t z ON z.k WHERE x.v" },
    }) |case| {
        errdefer std.debug.print("FROM t x {s}\n", .{case[1]});
        const found = try collectSource(arena, try std.fmt.allocPrint(arena, "SELECT x.id IS 1 AS n FROM t x {s}", .{case[1]}));
        try testing.expectEqualStrings(case[0], found);
    }
}

test "conditions: a RIGHT or FULL JOIN loses a side if another condition leaves out its NULLs" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // One letter for each join. sqlite3 tells which ones it changes in its `EXPLAIN QUERY PLAN`.
    for ([_][2][]const u8{
        .{ "r", "RIGHT JOIN t y ON x.v" },
        .{ "-", "RIGHT JOIN t y ON x.v WHERE x.k = 1" },
        .{ "r", "RIGHT JOIN t y ON x.v WHERE y.k = 1" },
        .{ "f", "FULL JOIN t y ON x.v" },
        .{ "l", "FULL JOIN t y ON x.v WHERE x.k" },
        .{ "r", "FULL JOIN t y ON x.v WHERE y.k" },
        .{ "-", "FULL JOIN t y ON x.v WHERE y.k AND x.k" },
        .{ "f", "FULL JOIN t y USING (k) WHERE k" },
        .{ "l", "FULL JOIN t y ON n" },
        // The condition of an ordinary join before a `RIGHT JOIN` does not count, but one that is moved to the `WHERE` does.
        .{ "-r", "JOIN t y ON x.k = y.k RIGHT JOIN t z ON z.k" },
        .{ "--", "JOIN t y ON n RIGHT JOIN t z ON z.k" },
        .{ "r-", "RIGHT JOIN t y ON x.v JOIN t z ON z.k = x.k" },
        .{ "r--", "RIGHT JOIN t y ON x.v LEFT JOIN t z ON z.k JOIN t w ON w.k = z.k" },
        // A table that cannot have NULLs changes every `RIGHT JOIN` after it, and none before it.
        .{ "--", "LEFT JOIN t y ON x.v RIGHT JOIN t z ON z.k WHERE y.k" },
        .{ "rl", "FULL JOIN t y ON x.v FULL JOIN t z ON z.k WHERE y.k" },
        .{ "r-", "RIGHT JOIN t y ON x.v RIGHT JOIN t z ON z.k WHERE y.k" },
        .{ "--", "RIGHT JOIN t y ON x.v RIGHT JOIN t z ON z.k WHERE x.k" },
        .{ "l-", "LEFT JOIN t y ON x.v FULL JOIN t z ON z.k WHERE x.k AND z.k" },
    }) |case| {
        errdefer std.debug.print("FROM t x {s}\n", .{case[1]});
        const conditions = try collect(arena, try std.fmt.allocPrint(arena, "SELECT x.id > 1 AS n FROM t x {s}", .{case[1]}));
        try testing.expectEqual(case[0].len, conditions.joins.len - 1);
        for (case[0], conditions.joins[1..]) |letter, join| {
            try testing.expectEqual(@as(u8, if (join.is_left and join.is_right) 'f' else if (join.is_left) 'l' else if (join.is_right) 'r' else '-'), letter);
        }
        try testing.expectEqual(if (std.mem.findLastAny(u8, case[0], "rf")) |i| i + 1 else null, conditions.last_right);
    }
}
