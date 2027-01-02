//! Finds the statements for which sqlite3 leaves open from which row the values outside of the aggregate functions come.
//!
//! Beside a `min` or `max`, these are the values of a row that has its result. If several rows have it, or if two functions have their results in
//! different rows, sqlite3 promises only that it is one of these rows. Which one it takes can even change when a constant becomes a variable,
//! because two functions that were the same are not the same any more.
//!
//! The rows of a group are equal in the terms of the `GROUP BY`, but they can still look different, such as 1 and 1.0. Beside a `min` or `max`, the
//! value of a term does not always come from the row with the result, so it is open if any rows of the group look different in it.
//!
//! This is decided for each value on its own. One that looks the same in all rows that it can come from is not open, whichever row is taken. But if a
//! value is open in one group, it counts as open in the whole statement.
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

/// A statement with a `min` or `max`, and the values in it that could be open.
///
/// In the texts that are made from it, a variable has only its number.
pub const Question = struct {
    select: Select,
    /// With the expression of a column in the place of its number or name. That would mean something else once the column is replaced.
    group_by: []const Expression,
    order_by: []const Select.OrderTerm,
    /// Every value outside of the aggregate functions, once. There is at least one.
    values: []const OuterValue,
    /// Which of `values` each column, the `HAVING`, and each term of the `ORDER BY` use.
    columns: []const []const usize,
    having: []const usize,
    order_terms: []const []const usize,
    extremes: []const *const Expression.Call,

    /// Writes a statement that gives one row with a value for each of `values`: 1 if the rows that it can come from look different in it in some
    /// group, and 0 if not.
    pub fn check(self: *const Question, arena: Allocator) ![]const u8 {
        const group_texts = try arena.alloc([]const u8, self.group_by.len);
        for (group_texts, self.group_by) |*text, *term| text.* = try std.fmt.allocPrint(arena, "{f}", .{term});
        const groups = try std.mem.join(arena, ", ", group_texts);
        var out: Io.Writer.Allocating = .init(arena);
        for (0..self.values.len) |i| try out.writer.print("{s}coalesce(max(is_open{d}), 0)", .{ if (i == 0) "SELECT " else ", ", i });
        for (self.values, 0..) |value, i| {
            const filter = if (value.is_term) "" else " FILTER (WHERE has_result)";
            try out.writer.print("{0s}min(look{1d}){2s} <> max(look{1d}){2s} AS is_open{1d}", .{ if (i == 0) " FROM (SELECT " else ", ", i, filter });
        }
        try out.writer.writeAll(" FROM (SELECT ");
        if (groups.len > 0) try out.writer.print("dense_rank() OVER (ORDER BY {s})", .{groups}) else try out.writer.writeAll("1");
        try out.writer.writeAll(" AS group_number, ");
        for (self.values, 0..) |value, i| {
            try dump.writeValueSql(&out.writer, value.text);
            try out.writer.print(" AS look{d}, ", .{i});
        }
        for (self.extremes, 0..) |call, i| {
            // If all values are NULL, so is the result, and it can be any of the rows.
            try out.writer.print("{s}({f}) IS ({s}({f}) OVER (", .{ if (i == 0) "" else " OR ", &call.arguments[0], call.name.text, &call.arguments[0] });
            if (groups.len > 0) try out.writer.print("PARTITION BY {s}", .{groups});
            try out.writer.writeAll("))");
        }
        const source = try std.fmt.allocPrint(arena, "{f}", .{&Select{ .columns = &.{.all}, .from = self.select.from, .where = self.select.where }});
        try out.writer.print(" AS has_result{s}) GROUP BY group_number)", .{source["SELECT *".len..]});
        return out.written();
    }

    /// Writes the statement without what uses a value that is open. Returns null if nothing does.
    pub fn rest(self: *const Question, arena: Allocator, is_open: []const bool) !?Rest {
        var replaced = false;
        const columns = try arena.dupe(Select.Column, self.select.columns);
        for (columns, self.columns) |*column, used| if (usesOpen(used, is_open)) {
            replaced = true;
            // Always 0, so that the others keep their places. It is an aggregate function, so that there is still one in the statement.
            column.value.expression = try azito.sql_expression.parse(arena, "count(NULL)");
        };
        const keeps_having = !usesOpen(self.having, is_open);
        const is_order_known = for (self.order_terms) |used| {
            if (usesOpen(used, is_open)) break false;
        } else true;
        if (!replaced and keeps_having and is_order_known) return null;

        // Other rows would be the same for a `DISTINCT` now, and the first of them decides the place.
        const keeps_order = is_order_known and keeps_having and !(self.select.is_distinct and replaced);
        const left: Select = .{
            .is_distinct = self.select.is_distinct,
            .columns = columns,
            .from = self.select.from,
            .where = self.select.where,
            .group_by = self.group_by,
            .having = if (keeps_having) self.select.having else null,
            .order_by = if (keeps_order) self.order_by else &.{},
            .limit = if (keeps_order) self.select.limit else null,
        };
        return .{ .sql = try std.fmt.allocPrint(arena, "{f}", .{&left}), .keeps_order = keeps_order };
    }

    fn usesOpen(used: []const usize, is_open: []const bool) bool {
        for (used) |i| if (is_open[i]) return true;
        return false;
    }
};

/// What is left of a statement.
pub const Rest = struct {
    sql: []const u8,
    /// Whether it still has the `ORDER BY` and the `LIMIT`.
    keeps_order: bool,
};

/// A value outside of the aggregate functions, as SQL.
const OuterValue = struct {
    text: []const u8,
    /// Whether it is a term of the `GROUP BY`, without its collation. Then it can come from any row of the group, and otherwise only from one
    /// that has the result of a `min` or `max`.
    is_term: bool,
};

/// Returns null if there is no `min` or `max` in the statement, nothing outside of the aggregate functions, or more than one `SELECT`. The result is owned by `arena` and
/// also points into `sql`.
pub fn read(arena: Allocator, sql: []const u8) !?Question {
    var reader: azito.sql_select.Reader = .init(arena, sql);
    const select = (try reader.next()) orelse return null;
    // The values of several `SELECT`s are compared as they are.
    if (select.rest.len > 0) return null;
    // No statement with a function has a `*`.
    for (select.columns) |*column| if (column.* != .value) return null;

    const group_by = try arena.alloc(Expression, select.group_by.len);
    const group_texts = try arena.alloc([]const u8, group_by.len);
    const terms = try arena.alloc([]const u8, group_by.len);
    for (group_by, group_texts, terms, select.group_by) |*term, *text, *inner, *given| {
        term.* = try withoutReference(arena, select.columns, given);
        text.* = try std.fmt.allocPrint(arena, "{f}", .{term});
        var operand: *const Expression = term;
        while (operand.* == .collate) operand = operand.collate.operand;
        inner.* = try std.fmt.allocPrint(arena, "{f}", .{operand});
    }

    var walker: Walker = .{ .arena = arena, .terms = terms };
    const columns = try arena.alloc([]const usize, select.columns.len);
    for (columns, select.columns) |*used, *column| used.* = try walker.valuesOf(&column.value.expression);
    const having: []const usize = if (select.having) |*condition| try walker.valuesOf(condition) else &.{};
    const order_by = try arena.dupe(Select.OrderTerm, select.order_by);
    const order_terms = try arena.alloc([]const usize, order_by.len);
    for (order_by, order_terms) |*term, *used| {
        term.expression = try withoutReference(arena, select.columns, &term.expression);
        used.* = try walker.valuesOf(&term.expression);
        // All rows of a group are equal in this one, even if they look different.
        const text = try std.fmt.allocPrint(arena, "{f}", .{&term.expression});
        for (group_texts) |group_text| if (std.mem.eql(u8, text, group_text)) {
            used.* = &.{};
        };
    }
    if (walker.extremes.items.len == 0 or walker.values.items.len == 0) return null;
    return .{
        .select = select,
        .group_by = group_by,
        .order_by = order_by,
        .values = walker.values.items,
        .columns = columns,
        .having = having,
        .order_terms = order_terms,
        .extremes = walker.extremes.items,
    };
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
    /// The terms of the `GROUP BY` without their collations.
    terms: []const []const u8,
    /// Every call of `min` or `max` as an aggregate function that was found.
    extremes: std.ArrayList(*const Expression.Call) = .empty,
    values: std.ArrayList(OuterValue) = .empty,
    /// The places in `values` of those in the current expression.
    used: std.ArrayList(usize) = .empty,

    /// Returns the places in `values` of what the expression uses outside of the aggregate functions.
    fn valuesOf(self: *Walker, expression: *const Expression) Allocator.Error![]const usize {
        self.used = .empty;
        try self.walk(expression);
        return self.used.items;
    }

    fn use(self: *Walker, value: OuterValue) Allocator.Error!void {
        const place = for (self.values.items, 0..) |known, i| {
            if (known.is_term == value.is_term and std.mem.eql(u8, known.text, value.text)) break i;
        } else self.values.items.len;
        if (place == self.values.items.len) try self.values.append(self.arena, value);
        try self.used.append(self.arena, place);
    }

    fn walk(self: *Walker, expression: *const Expression) Allocator.Error!void {
        const text = try std.fmt.allocPrint(self.arena, "{f}", .{expression});
        for (self.terms) |term| if (std.mem.eql(u8, term, text)) return self.use(.{ .text = text, .is_term = true });
        switch (expression.*) {
            .null, .number, .text, .blob, .variable => {},
            .name => |name| {
                const is_truth = name.table == null and name.column.quote == .none and
                    (std.ascii.eqlIgnoreCase(name.column.text, "true") or std.ascii.eqlIgnoreCase(name.column.text, "false"));
                if (!is_truth) try self.use(.{ .text = text, .is_term = false });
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

test "open row: what uses an open value is taken out of a statement, and nothing else" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { []const u8, []const []const u8, ?[]const u8, bool }{
        .{ "SELECT a, max(b), b + 1 AS z FROM t WHERE a > ?", &.{ "a", "b" }, "SELECT count(NULL), max(b), count(NULL) AS \"z\" FROM \"t\" WHERE (a > ?1)", true },
        .{ "SELECT a, max(b), b + 1 AS z FROM t", &.{"b"}, "SELECT a, max(b), count(NULL) AS \"z\" FROM \"t\"", true },
        .{ "SELECT count(*), a FROM t ORDER BY min(b), 1", &.{"a"}, "SELECT count(*), count(NULL) FROM \"t\" ORDER BY min(b) ASC NULLS FIRST, count(*) ASC NULLS FIRST", true },
        .{ "SELECT max(b), true, c FROM t HAVING a", &.{"a"}, "SELECT max(b), true, c FROM \"t\"", false },
        .{ "SELECT max(b), true, c FROM t HAVING a", &.{"c"}, "SELECT max(b), true, count(NULL) FROM \"t\" HAVING a", true },
        .{ "SELECT max(b), a FROM t HAVING count(*) > 1 LIMIT 2", &.{"a"}, "SELECT max(b), count(NULL) FROM \"t\" HAVING (count(*) > 1) LIMIT 2", true },
        .{ "SELECT max(b), a FROM t HAVING c", &.{}, null, true },
        // The number and the name mean the column as it was.
        .{ "SELECT a AS z, max(b) FROM t GROUP BY z ORDER BY 2, 1 DESC LIMIT 3", &.{"a"}, "SELECT count(NULL) AS \"z\", max(b) FROM \"t\" GROUP BY a ORDER BY max(b) ASC NULLS FIRST, a DESC NULLS LAST LIMIT 3", true },
        .{ "SELECT -5, a, max(b) FROM t GROUP BY 1, 2 COLLATE nocase", &.{"a"}, "SELECT (-5), count(NULL), max(b) FROM \"t\" GROUP BY NULL, (a COLLATE \"nocase\")", true },
        // The order of the groups uses it, or a value that is equal in the whole group.
        .{ "SELECT max(b), 1 FROM t GROUP BY a ORDER BY c, a LIMIT 1", &.{"c"}, "SELECT max(b), 1 FROM \"t\" GROUP BY a", false },
        .{ "SELECT max(b), 1 FROM t GROUP BY a ORDER BY a LIMIT 1", &.{"a"}, null, true },
        .{ "SELECT DISTINCT max(b), a FROM t GROUP BY a ORDER BY a", &.{"a"}, "SELECT DISTINCT max(b), count(NULL) FROM \"t\" GROUP BY a", false },
    }) |case| {
        const sql, const open, const expected, const keeps_order = case;
        errdefer std.debug.print("sql: {s}\n", .{sql});
        const question = (try read(arena, sql)) orelse return error.NoQuestion;
        const is_open = try arena.alloc(bool, question.values.len);
        var found: usize = 0;
        for (is_open, question.values) |*flag, value| {
            flag.* = for (open) |text| {
                if (std.mem.eql(u8, text, value.text)) break true;
            } else false;
            found += @intFromBool(flag.*);
        }
        try testing.expectEqual(open.len, found);
        const rest = (try question.rest(arena, is_open)) orelse {
            try testing.expectEqual(null, expected);
            continue;
        };
        try testing.expectEqualStrings(expected orelse return error.NothingIsOpen, rest.sql);
        try testing.expectEqual(keeps_order, rest.keeps_order);
    }
    for ([_][]const u8{
        "SELECT a, b FROM t",
        "SELECT a, count(*), sum(b) FROM t",
        "SELECT a, max(a, b), min(a, 1) FROM t GROUP BY a",
        "SELECT max(b), count(*) + 1, min(a) || 'x' FROM t",
    }) |sql| {
        errdefer std.debug.print("sql: {s}\n", .{sql});
        try testing.expectEqual(null, try read(arena, sql));
    }
}

test "open row: a value is open only if the rows that it can come from look different in it" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "open.db",
                \\CREATE TABLE t(id INTEGER PRIMARY KEY, g TEXT COLLATE nocase, n, c TEXT COLLATE nocase);
                \\INSERT INTO t VALUES (1, 'x', 1, 'a'), (2, 'X', 2, 'b'), (3, 'x', 2.0, 'B'), (4, 'y', NULL, 'c'), (5, 'y', NULL, 'd'), (6, 'z', 7, 'e');
                \\CREATE TABLE empty(id, n);
            );
            // The values that are open.
            const cases = [_]struct { []const u8, []const []const u8 }{
                .{ "SELECT id, min(n) FROM t", &.{} },
                .{ "SELECT id, max(n) FROM t", &.{} },
                .{ "SELECT id, max(n) FROM t WHERE id < 4", &.{"id"} },
                .{ "SELECT id, max(DISTINCT n) FROM t WHERE id < 4", &.{"id"} },
                .{ "SELECT id, max(n) FROM t WHERE id < 3", &.{} },
                .{ "SELECT id, max(n) FROM t WHERE id IN (4, 5)", &.{"id"} },
                .{ "SELECT id, max(n) FROM t WHERE id = 4", &.{} },
                .{ "SELECT id, max(n) FROM empty", &.{} },
                // The collation is that of the argument.
                .{ "SELECT id, max(c) FROM t WHERE id < 4", &.{"id"} },
                .{ "SELECT id, max(c COLLATE binary) FROM t WHERE id < 4", &.{} },
                .{ "SELECT id, max(+c) FROM t WHERE id < 4", &.{"id"} },
                // Two functions, with their results in the same row or not.
                .{ "SELECT id, min(n), min(c) FROM t WHERE id < 4", &.{} },
                .{ "SELECT id, min(n) FROM t WHERE id < 3 ORDER BY max(n)", &.{"id"} },
                .{ "SELECT id, count(*) FROM t HAVING max(id) > min(id)", &.{"id"} },
                // Several rows have the result, but not all of their values are different.
                .{ "SELECT id, g, n + g, max(n) FROM t WHERE id IN (4, 5) HAVING c", &.{ "id", "c" } },
                // One row has the result, but the rows look different in the term. So only the term is open.
                .{ "SELECT id, g || n, max(id) FROM t GROUP BY g", &.{"g"} },
                .{ "SELECT id, max(id) FROM t GROUP BY g", &.{} },
                .{ "SELECT g, max(id) FROM t WHERE id <> 2 GROUP BY g", &.{} },
                .{ "SELECT g, max(id) FROM t GROUP BY g || ''", &.{} },
                .{ "SELECT n, id, max(id) FROM t GROUP BY n", &.{"n"} },
                .{ "SELECT n, max(id) FROM t WHERE id <> 3 GROUP BY n", &.{} },
                // The collation of the term does not matter.
                .{ "SELECT +c, c, max(id) FROM t GROUP BY +c COLLATE nocase", &.{"(+c)"} },
                // Several rows have the result, but they look the same in the term.
                .{ "SELECT id, g, max(n) FROM t WHERE id > 3 GROUP BY g", &.{"id"} },
                .{ "SELECT id, g, max(n) FROM t WHERE id <> 4 GROUP BY g", &.{ "id", "g" } },
                .{ "SELECT id, max(n) FROM t WHERE id <> 4 GROUP BY g COLLATE binary", &.{} },
                .{ "SELECT id, g AS z, max(n) FROM t WHERE id > 4 GROUP BY 2, z", &.{} },
                .{ "SELECT 5, id, max(n) FROM t WHERE id > 4 GROUP BY 1", &.{} },
                .{ "SELECT 5, id, max(n) FROM t WHERE id > 3 AND id < 6 GROUP BY 1", &.{"id"} },
                // All rows of a join count.
                .{ "SELECT x.id, y.id, max(y.id) FROM t x CROSS JOIN t y", &.{"x.id"} },
                .{ "SELECT y.n, max(y.id) FROM t x LEFT JOIN t y ON y.id = x.id", &.{} },
            };
            var questions: [cases.len]Question = undefined;
            var list: [cases.len]statements.Statement = undefined;
            for (&list, &questions, cases) |*statement, *question, case| {
                question.* = (try read(arena, case[0])) orelse return error.NoQuestion;
                statement.* = .{ .sql = try question.check(arena), .columns = question.values.len };
            }
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}", .{log.written()});
            for (try statements.run(arena, space, sqlite3, "open.db", &list, &log.writer), cases, list, questions) |answer, case, statement, question| {
                errdefer std.debug.print("sql: {s}\ncheck: {s}\nsqlite3: {any} {?s}\n", .{ case[0], statement.sql, answer.rows, answer.refusal });
                try testing.expectEqual(1, answer.rows.len);
                var found: std.ArrayList([]const u8) = .empty;
                for (question.values, answer.rows[0]) |value, flag| if (flag.integer == 1) try found.append(arena, value.text);
                try testing.expectEqualDeep(case[1], found.items);
            }
        }
    }.run);
}
