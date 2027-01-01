//! Finds the statements for which sqlite3 leaves open from which row the values outside of the aggregate functions come.
//!
//! Beside a `min` or `max`, these are the values of a row that has its result. If several rows have it, or if two functions have their results in
//! different rows, sqlite3 promises only that it is one of these rows. Which one it takes can even change when a constant becomes a variable,
//! because two functions that were the same are not the same any more.
//!
//! The rows of a group are equal in the terms of the `GROUP BY`, but they can still look different, such as 1 and 1.0. Beside a `min` or `max`, the
//! value of a term does not always come from the row with the result, so it is open too if the rows look different in it.
//!
//! Without a `min` or `max`, sqlite3 promises nothing about the row either. But it always takes the first one that it reads, and the statements of
//! `query_gen.zig` leave only one order in which the rows can be read. So nothing counts as open there, and everything is compared.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;
const azito = @import("azito");
const Expression = azito.sql_expression.Expression;
const Select = azito.sql_select.Select;
const create = @import("query_tests.zig").create;
const dump = @import("dump.zig");
const forEach = @import("evaluate_tests.zig").forEach;
const oracle = @import("sqlite3.zig");
const statements = @import("statements.zig");
const Workspace = @import("workspace.zig").Workspace;

/// What to ask sqlite3 about a statement, and what is left of the statement if the row is open.
///
/// In both texts, a variable has only its number.
pub const Parts = struct {
    /// A statement with one value. It is 1 if some group has more than one row with a result, or looks different in a term, and 0 if not.
    check: []const u8,
    /// The statement without everything that depends on the row. Each column that does is replaced by one that is always 0, so the others keep
    /// their places.
    rest: []const u8,
    /// Whether `rest` still has the `ORDER BY` and the `LIMIT`.
    keeps_order: bool,
    /// The variables of the statement.
    variables: azito.sql_expression.Variables,
};

/// Returns null if nothing in the statement depends on the row of a `min` or `max`. The result is owned by `arena` and also points into `sql`.
pub fn divide(arena: Allocator, sql: []const u8) !?Parts {
    var reader: azito.sql_select.Reader = .init(arena, sql);
    const select = (try reader.next()) orelse return null;
    var walker: Walker = .{ .arena = arena };

    var depends = false;
    const columns = try arena.dupe(Select.Column, select.columns);
    for (columns) |*column| switch (column.*) {
        // No statement with a function has one of these.
        .all, .all_of => return null,
        .value => |*value| if (try walker.usesRow(&value.expression)) {
            depends = true;
            // An aggregate function, so that there is still one in the statement.
            value.expression = try azito.sql_expression.parse(arena, "count(NULL)");
        },
    };
    const keeps_having = if (select.having) |*having| !try walker.usesRow(having) else true;

    // The number or the name of a column would now mean what that column was replaced by.
    const group_by = try arena.alloc(Expression, select.group_by.len);
    const group_texts = try arena.alloc([]const u8, group_by.len);
    for (group_by, group_texts, select.group_by) |*term, *text, *given| {
        term.* = try withoutReference(arena, select.columns, given);
        text.* = try std.fmt.allocPrint(arena, "{f}", .{term});
    }
    var is_order_known = true;
    const order_by = try arena.dupe(Select.OrderTerm, select.order_by);
    for (order_by) |*term| {
        term.expression = try withoutReference(arena, select.columns, &term.expression);
        if (!try walker.usesRow(&term.expression)) continue;
        // All rows of a group are equal in this one.
        const text = try std.fmt.allocPrint(arena, "{f}", .{&term.expression});
        for (group_texts) |group_text| {
            if (std.mem.eql(u8, text, group_text)) break;
        } else is_order_known = false;
    }
    if (walker.extremes.items.len == 0 or (!depends and keeps_having and is_order_known)) return null;

    // Of the rows that are the same for a `DISTINCT`, the first one decides the place.
    const keeps_order = is_order_known and keeps_having and !select.is_distinct;
    const rest: Select = .{
        .is_distinct = select.is_distinct,
        .columns = columns,
        .from = select.from,
        .where = select.where,
        .group_by = group_by,
        .having = if (keeps_having) select.having else null,
        .order_by = if (keeps_order) order_by else &.{},
        .limit = if (keeps_order) select.limit else null,
    };
    return .{
        .check = try writeCheck(arena, &select, group_texts, walker.extremes.items),
        .rest = try std.fmt.allocPrint(arena, "{f}", .{&rest}),
        .keeps_order = keeps_order,
        .variables = select.variables,
    };
}

/// Writes the statement that counts the rows of each group that have the result of at least one of `extremes`, and compares how its terms look.
fn writeCheck(arena: Allocator, select: *const Select, group_texts: []const []const u8, extremes: []const *const Expression.Call) ![]const u8 {
    const groups = try std.mem.join(arena, ", ", group_texts);
    var out: Io.Writer.Allocating = .init(arena);
    try out.writer.writeAll("SELECT EXISTS (SELECT 1 FROM (SELECT ");
    if (groups.len > 0) try out.writer.print("dense_rank() OVER (ORDER BY {s})", .{groups}) else try out.writer.writeAll("1");
    try out.writer.writeAll(" AS group_number, ");
    for (group_texts) |text| {
        try dump.writeValueSql(&out.writer, text);
        try out.writer.writeAll(" || ' ' || ");
    }
    try out.writer.writeAll("'' AS look, ");
    for (extremes, 0..) |call, i| {
        // If all values are NULL, so is the result, and it can be any of the rows.
        try out.writer.print("{s}({f}) IS ({s}({f}) OVER (", .{ if (i == 0) "" else " OR ", &call.arguments[0], call.name.text, &call.arguments[0] });
        if (groups.len > 0) try out.writer.print("PARTITION BY {s}", .{groups});
        try out.writer.writeAll("))");
    }
    const source = try std.fmt.allocPrint(arena, "{f}", .{&Select{ .columns = &.{.all}, .from = select.from, .where = select.where }});
    try out.writer.print(" AS has_result{s}) GROUP BY group_number HAVING sum(has_result) > 1 OR min(look) <> max(look))", .{source["SELECT *".len..]});
    return out.written();
}

/// Returns the term of a `GROUP BY` or `ORDER BY` with the expression of a column in the place of its number or name.
fn withoutReference(arena: Allocator, columns: []const Select.Column, term: *const Expression) Allocator.Error!Expression {
    switch (term.*) {
        .collate => |collate| {
            const operand = try arena.create(Expression);
            operand.* = try withoutReference(arena, columns, collate.operand);
            return .{ .collate = .{ .operand = operand, .collation = collate.collation } };
        },
        .number => |digits| {
            const place = std.fmt.parseInt(usize, digits, 10) catch return term.*;
            return if (place >= 1 and place <= columns.len) withoutNumber(&columns[place - 1].value.expression) else term.*;
        },
        .name => |name| {
            if (name.table != null) return term.*;
            for (columns) |*column| {
                if (std.ascii.eqlIgnoreCase(column.value.alias orelse continue, name.column.text)) return withoutNumber(&column.value.expression);
            }
            return term.*;
        },
        else => return term.*,
    }
}

/// A number would mean a column again, even below a sign. It is the same for all rows, and so is a NULL.
fn withoutNumber(expression: *const Expression) Expression {
    var inner = expression;
    while (true) switch (inner.*) {
        .unary => |unary| inner = unary.operand,
        .collate => |collate| inner = collate.operand,
        .number => return .null,
        else => return expression.*,
    };
}

const Walker = struct {
    arena: Allocator,
    /// Every call of `min` or `max` as an aggregate function that was found.
    extremes: std.ArrayList(*const Expression.Call) = .empty,
    found_name: bool = false,

    /// Whether there is a name outside of the aggregate functions.
    fn usesRow(self: *Walker, expression: *const Expression) Allocator.Error!bool {
        self.found_name = false;
        try self.walk(expression);
        return self.found_name;
    }

    fn walk(self: *Walker, expression: *const Expression) Allocator.Error!void {
        switch (expression.*) {
            .null, .number, .text, .blob, .variable => {},
            .name => |name| {
                const is_truth = name.table == null and name.column.quote == .none and
                    (std.ascii.eqlIgnoreCase(name.column.text, "true") or std.ascii.eqlIgnoreCase(name.column.text, "false"));
                if (!is_truth) self.found_name = true;
            },
            .unary => |unary| try self.walk(unary.operand),
            .binary => |binary| for ([_]*const Expression{ binary.left, binary.right }) |operand| try self.walk(operand),
            .match => |match| {
                for ([_]*const Expression{ match.value, match.pattern }) |operand| try self.walk(operand);
                if (match.escape) |escape| try self.walk(escape);
            },
            .between => |between| for ([_]*const Expression{ between.value, between.lower, between.upper }) |operand| try self.walk(operand),
            .in => |in| {
                try self.walk(in.value);
                for (in.items) |*item| try self.walk(item);
            },
            .case => |case| {
                if (case.operand) |operand| try self.walk(operand);
                for (case.branches) |*branch| for ([_]*const Expression{ &branch.when, &branch.then }) |part| try self.walk(part);
                if (case.otherwise) |otherwise| try self.walk(otherwise);
            },
            .collate => |collate| try self.walk(collate.operand),
            .cast => |cast| try self.walk(cast.operand),
            .call => |*call| if (azito.resolve.isAggregate(call.name.text, call.arguments.len)) {
                const function = azito.aggregate.Function.find(call.name.text) orelse return;
                if (function.isExtreme()) try self.extremes.append(self.arena, call);
            } else for (call.arguments) |*argument| try self.walk(argument),
        }
    }
};

test "open row: what depends on the row is taken out of a statement" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { []const u8, []const u8, bool }{
        .{ "SELECT a, max(b), b + 1 AS z FROM t WHERE a > ?", "SELECT count(NULL), max(b), count(NULL) AS \"z\" FROM \"t\" WHERE (a > ?1)", true },
        .{ "SELECT count(*), a FROM t ORDER BY min(b), 1", "SELECT count(*), count(NULL) FROM \"t\" ORDER BY min(b) ASC NULLS FIRST, count(*) ASC NULLS FIRST", true },
        .{ "SELECT max(b), true FROM t HAVING a", "SELECT max(b), true FROM \"t\"", false },
        .{ "SELECT max(b), a FROM t HAVING count(*) > 1 LIMIT 2", "SELECT max(b), count(NULL) FROM \"t\" HAVING (count(*) > 1) LIMIT 2", true },
        // The number and the name mean the column as it was.
        .{ "SELECT a AS z, max(b) FROM t GROUP BY z ORDER BY 2, 1 DESC LIMIT 3", "SELECT count(NULL) AS \"z\", max(b) FROM \"t\" GROUP BY a ORDER BY max(b) ASC NULLS FIRST, a DESC NULLS LAST LIMIT 3", true },
        .{ "SELECT -5, a, max(b) FROM t GROUP BY 1, 2 COLLATE nocase", "SELECT (-5), count(NULL), max(b) FROM \"t\" GROUP BY NULL, (a COLLATE \"nocase\")", true },
        // The order of the groups depends on the row.
        .{ "SELECT max(b), 1 FROM t GROUP BY a ORDER BY c, a LIMIT 1", "SELECT max(b), 1 FROM \"t\" GROUP BY a", false },
        .{ "SELECT DISTINCT max(b), a FROM t GROUP BY a ORDER BY a", "SELECT DISTINCT max(b), count(NULL) FROM \"t\" GROUP BY a", false },
    }) |case| {
        errdefer std.debug.print("sql: {s}\n", .{case[0]});
        const parts = (try divide(arena, case[0])).?;
        try testing.expectEqualStrings(case[1], parts.rest);
        try testing.expectEqual(case[2], parts.keeps_order);
    }
    for ([_][]const u8{
        "SELECT a, b FROM t",
        "SELECT a, count(*), sum(b) FROM t",
        "SELECT a, max(a, b), min(a, 1) FROM t GROUP BY a",
        "SELECT max(b), count(*) + 1, min(a) || 'x' FROM t",
        "SELECT max(b) FROM t GROUP BY a HAVING min(b) > 1 ORDER BY a",
    }) |sql| {
        errdefer std.debug.print("sql: {s}\n", .{sql});
        try testing.expectEqual(null, try divide(arena, sql));
    }
}

test "open row: a row is open only if several have the result of a min or max, or look different in a term" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "open.db",
                \\CREATE TABLE t(id INTEGER PRIMARY KEY, g TEXT COLLATE nocase, n, c TEXT COLLATE nocase);
                \\INSERT INTO t VALUES (1, 'x', 1, 'a'), (2, 'X', 2, 'b'), (3, 'x', 2.0, 'B'), (4, 'y', NULL, 'c'), (5, 'y', NULL, 'd'), (6, 'z', 7, 'e');
                \\CREATE TABLE empty(id, n);
            );
            const cases = [_]struct { []const u8, bool }{
                .{ "SELECT id, min(n) FROM t", false },
                .{ "SELECT id, max(n) FROM t", false },
                .{ "SELECT id, max(n) FROM t WHERE id < 4", true },
                .{ "SELECT id, max(DISTINCT n) FROM t WHERE id < 4", true },
                .{ "SELECT id, max(n) FROM t WHERE id < 3", false },
                .{ "SELECT id, max(n) FROM t WHERE id IN (4, 5)", true },
                .{ "SELECT id, max(n) FROM t WHERE id = 4", false },
                .{ "SELECT id, max(n) FROM empty", false },
                // The collation is that of the argument.
                .{ "SELECT id, max(c) FROM t WHERE id < 4", true },
                .{ "SELECT id, max(c COLLATE binary) FROM t WHERE id < 4", false },
                .{ "SELECT id, max(+c) FROM t WHERE id < 4", true },
                // Two functions, with their results in the same row or not.
                .{ "SELECT id, min(n), min(c) FROM t WHERE id < 4", false },
                .{ "SELECT id, min(n) FROM t WHERE id < 3 ORDER BY max(n)", true },
                .{ "SELECT id, count(*) FROM t HAVING max(id) > min(id)", true },
                // Each group has its own row.
                .{ "SELECT id, max(id) FROM t WHERE id > 1 GROUP BY g", true },
                .{ "SELECT id, max(id) FROM t WHERE id <> 2 GROUP BY g", false },
                .{ "SELECT id, max(id) FROM t WHERE id > 1 GROUP BY g || ''", false },
                .{ "SELECT n, max(id) FROM t GROUP BY n", true },
                .{ "SELECT n, max(id) FROM t WHERE id <> 3 GROUP BY n", false },
                .{ "SELECT id, max(n) FROM t WHERE id > 3 GROUP BY g", true },
                .{ "SELECT id, max(n) FROM t WHERE id <> 4 GROUP BY g COLLATE binary", false },
                .{ "SELECT id, g AS z, max(n) FROM t WHERE id > 4 GROUP BY 2, z", false },
                .{ "SELECT 5, id, max(n) FROM t WHERE id > 4 GROUP BY 1", false },
                .{ "SELECT 5, id, max(n) FROM t WHERE id > 3 AND id < 6 GROUP BY 1", true },
                // All rows of a join count.
                .{ "SELECT x.id, max(y.id) FROM t x CROSS JOIN t y", true },
                .{ "SELECT y.n, max(y.id) FROM t x LEFT JOIN t y ON y.id = x.id", false },
            };
            var list: [cases.len]statements.Statement = undefined;
            for (&list, cases) |*statement, case| statement.* = .{ .sql = (try divide(arena, case[0])).?.check, .columns = 1 };
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}", .{log.written()});
            for (try statements.run(arena, space, sqlite3, "open.db", &list, &log.writer), cases, list) |answer, case, statement| {
                errdefer std.debug.print("sql: {s}\ncheck: {s}\nsqlite3: {any} {?s}\n", .{ case[0], statement.sql, answer.rows, answer.refusal });
                try testing.expectEqualDeep(@as([]const []const statements.Value, &.{&.{.{ .integer = @intFromBool(case[1]) }}}), answer.rows);
            }
        }
    }.run);
}
