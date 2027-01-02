//! Finds the conditions of a `HAVING` that count as part of the `WHERE`, with the choice of sqlite3 3.55.
//!
//! These are computed for each row before there are groups, and not once for each group. So nothing is computed from the
//! rows that they leave out, and they can limit the rowids that are read.
//!
//! A condition between the outer `AND`s is moved if it needs nothing but constants and terms of the `GROUP BY`. But values
//! that are equal can still be different, such as 1 and 1.0, or `a` and `A` with `NOCASE`, and then a condition could keep only
//! some rows of a group. So a term counts only in these places:
//!
//! * Its collation has to be `BINARY`.
//! * It is the whole condition, or an operand of a comparison, `IN`, `BETWEEN`, `IS NULL`, `NOT`, `AND`, or `OR`. These have
//!   the same answer for equal values. `IS TRUE` and `CASE` have too, but sqlite3 does not count them.
//! * Anywhere else, the expression has to be text for sure: a column with the affinity TEXT, a `CAST` to it, or a `||`.
//!
//! A written `0` or `false` stays where it is, unlike `0.0`.
//!
//! The same places count if a condition from outside of a `SELECT` in a `FROM` is computed inside of it, before equal rows become one. Then the columns of the `SELECT` are the terms. `subquery.zig` asks for this.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Affinity = @import("create_table.zig").Affinity;
const Definition = @import("create_table.zig").Definition;
const resolve = @import("resolve.zig");
const Expression = resolve.Expression;
const writtenTruth = @import("evaluate.zig").writtenTruth;
const testing = std.testing;

/// What is left of a `HAVING`, and what was taken out of it.
pub const Divided = struct {
    /// With a 1 in the place of each condition that was moved.
    rest: *const Expression,
    /// In the order in which they are written.
    moved: []const *const Expression,
};

/// Divides the condition of a `HAVING`. `terms` are those of the `GROUP BY` whose collation is `BINARY`, and `definitions` are
/// those of `Query.tables`. The result points into `having`, and what is new is owned by `arena`.
pub fn divide(arena: Allocator, having: *const Expression, terms: []const *const Expression, definitions: []const *const Definition) Allocator.Error!Divided {
    var divider: Divider = .{ .arena = arena, .terms = terms, .definitions = definitions };
    const rest = try divider.take(having);
    return .{ .rest = rest, .moved = divider.moved.items };
}

/// Whether the condition has the same answer for equal values of the columns of the table with the index `table`, and needs nothing else. `are_binary` tells of each column whether its collation is `BINARY`. Otherwise the
/// column does not count.
pub fn isSameForEqual(condition: *const Expression, definitions: []const *const Definition, table: usize, are_binary: []const bool) bool {
    const divider: Divider = .{ .arena = undefined, .terms = &.{}, .definitions = definitions, .columns = .{ .table = table, .are_binary = are_binary } };
    return divider.isMovable(condition, true);
}

const Divider = struct {
    arena: Allocator,
    terms: []const *const Expression,
    definitions: []const *const Definition,
    /// More terms: some columns of one table.
    columns: ?struct { table: usize, are_binary: []const bool } = null,
    moved: std.ArrayList(*const Expression) = .empty,

    /// Moves what can be moved, and returns the rest.
    fn take(self: *Divider, condition: *const Expression) Allocator.Error!*const Expression {
        // Unlike in a `WHERE`, sqlite3 does not look for an `AND` below a `COLLATE` here.
        const inner = resolve.withoutAlias(condition);
        if (inner.* == .binary and inner.binary.operator == .@"and") {
            const left = try self.take(inner.binary.left);
            const right = try self.take(inner.binary.right);
            return self.keep(.{ .binary = .{ .operator = .@"and", .left = left, .right = right } });
        }
        // For sqlite3, `a IN ()` with a function in `a` is `a AND false`.
        if (inner.* == .in and inner.in.items.len == 0) return self.keep(.{ .in = .{ .value = try self.take(inner.in.value), .items = &.{} } });
        if (resolve.isWrittenFalse(inner) or !self.isMovable(inner, true)) return inner;
        try self.moved.append(self.arena, inner);
        return &.{ .number = "1" };
    }

    fn keep(self: *Divider, value: Expression) Allocator.Error!*const Expression {
        const created = try self.arena.create(Expression);
        created.* = value;
        return created;
    }

    /// Whether the expression needs only constants and terms in places where they count. `is_compared` tells whether what is
    /// around the expression has the same answer for equal values.
    ///
    /// A tree can be deep and this calls itself, so it must not need much of the stack. Nothing is copied out of the tree, and
    /// what has many parts has a function of its own.
    fn isMovable(self: *const Divider, expression: *const Expression, is_compared: bool) bool {
        const inner = resolve.withoutAlias(expression);
        for (self.terms) |term| if (isSameButCollate(inner, term)) return is_compared or self.isText(inner);
        if (self.isColumn(resolve.withoutCollate(inner))) return is_compared or self.isText(inner);
        switch (inner.*) {
            .null, .number, .text, .blob, .variable => return true,
            .name => |*reference| return switch (reference.*) {
                .boolean => true,
                .derived => |derived| derived.presence == null and self.isMovable(derived.expression, is_compared),
                .column, .rowid, .merged, .alias => false,
            },
            .unary => |*unary| return self.isMovable(unary.operand, switch (unary.operator) {
                .not, .is_null, .not_null => true,
                .negate, .plus, .bit_not => false,
            }),
            .binary => |*binary| {
                const compares = areCompared(binary);
                return self.isMovable(binary.left, compares) and self.isMovable(binary.right, compares);
            },
            .match => |*match| return self.isMovable(match.value, false) and self.isMovable(match.pattern, false) and self.isNullOrMovable(match.escape),
            .between => |*between| return self.isMovable(between.value, true) and self.isMovable(between.lower, true) and self.isMovable(between.upper, true),
            .in => |*in| return self.isMovable(in.value, true) and self.areMovable(in.items, true),
            .case => |*case| return self.isCaseMovable(case),
            .collate => |*collate| return self.isMovable(collate.operand, false),
            .cast => |*cast| return self.isMovable(cast.operand, false),
            .call => |*call| return !resolve.isAggregate(call.name.text, call.arguments.len) and self.areMovable(call.arguments, false),
        }
    }

    /// Whether the expression is one of `columns`.
    fn isColumn(self: *const Divider, expression: *const Expression) bool {
        const columns = self.columns orelse return false;
        if (expression.* != .name or expression.name != .column) return false;
        const column = expression.name.column;
        return column.table == columns.table and columns.are_binary[column.index];
    }

    fn areCompared(binary: *const Expression.Binary) bool {
        return switch (binary.operator) {
            .@"and", .@"or", .equal, .not_equal, .less, .less_equal, .greater, .greater_equal => true,
            // `IS TRUE` is an operator of its own.
            .is, .is_not => writtenTruth(binary.right) == null,
            .bit_and, .bit_or, .shift_left, .shift_right, .add, .subtract, .multiply, .divide, .remainder, .concat, .arrow, .long_arrow => false,
        };
    }

    fn isCaseMovable(self: *const Divider, case: *const Expression.Case) bool {
        for (case.branches) |*branch| if (!self.isMovable(&branch.when, false) or !self.isMovable(&branch.then, false)) return false;
        return self.isNullOrMovable(case.operand) and self.isNullOrMovable(case.otherwise);
    }

    fn isNullOrMovable(self: *const Divider, expression: ?*const Expression) bool {
        return self.isMovable(expression orelse return true, false);
    }

    fn areMovable(self: *const Divider, expressions: []const Expression, are_compared: bool) bool {
        for (expressions) |*expression| if (!self.isMovable(expression, are_compared)) return false;
        return true;
    }

    /// Whether sqlite3 knows that the value is no number, so that equal values are the same bytes.
    fn isText(self: *const Divider, expression: *const Expression) bool {
        if (expression.* == .binary) return expression.binary.operator == .concat;
        const inner = resolve.withoutCollate(expression);
        return switch (inner.*) {
            .name => |reference| reference == .column and self.definitions[reference.column.table].columns[reference.column.index].affinity == .text,
            .cast => |*cast| Affinity.ofType(cast.type_name) == .text,
            else => false,
        };
    }
};

/// Like `resolve.isSame`, but one of the two can have more `COLLATE`s around it.
fn isSameButCollate(first: *const Expression, second: *const Expression) bool {
    var a = resolve.withoutAlias(first);
    var b = resolve.withoutAlias(second);
    while (a.* == .collate and b.* != .collate) a = resolve.withoutAlias(a.collate.operand);
    while (b.* == .collate and a.* != .collate) b = resolve.withoutAlias(b.collate.operand);
    return resolve.isSame(a, b);
}

const test_table = "CREATE TABLE t(id INTEGER PRIMARY KEY, a, b, s TEXT, d INT)";

/// Divides the `HAVING` of `source`, and writes what is left and then what was moved. All terms count as `BINARY`.
fn divideSource(arena: Allocator, source: []const u8) ![]const u8 {
    const definition = (try @import("create_table.zig").parse(arena, test_table)).?;
    const entry: @import("schema.zig").Entry = .{ .object = .{ .table = .{ .definition = definition } }, .name = "t", .table_name = "t", .root_page = 2, .sql = test_table };
    var reader: @import("sql_select.zig").Reader = .init(arena, source);
    const select = (try reader.next()).?;
    const query = try resolve.resolve(arena, &select, &.{entry});
    const terms = try arena.alloc(*const Expression, query.group_by.len);
    for (terms, query.group_by) |*term, *resolved| term.* = resolved;
    const divided = try divide(arena, &query.having.?, terms, &.{query.tables[0].definition});
    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.print("{f}", .{divided.rest});
    for (divided.moved) |moved| try out.writer.print("; {f}", .{moved});
    return out.written();
}

/// Checks whether each of the conditions is moved if it is alone.
fn expectMoved(expected: bool, group_by: []const u8, conditions: []const []const u8) !void {
    for (conditions) |condition| {
        errdefer std.debug.print("GROUP BY {s} HAVING {s}\n", .{ group_by, condition });
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const found = try divideSource(arena, try std.fmt.allocPrint(arena, "SELECT count(*) FROM t GROUP BY {s} HAVING {s}", .{ group_by, condition }));
        try testing.expectEqual(expected, std.mem.startsWith(u8, found, "1; "));
    }
}

test "having: a condition is moved if equal terms cannot change it" {
    try expectMoved(true, "a", &.{
        "a",            "a = 1",     "1 IS NOT a",             "a IS NULL",         "a IN (1, a)",     "1 NOT IN (a)",    "a BETWEEN 1 AND a",          "NOT a", "a = 1 OR a > 2", "abs(a = 1)",
        "(a = 1) || 1", "NOT NOT a", "a COLLATE nocase = 1",   "a = abs(1)",        "(a = 1) IS TRUE", "a IS (true = 1)", "CASE WHEN a = 1 THEN 1 END", "0.0",   "NULL",           "true",
        "?1 + 1",       "abs(1)",    "(a = 1) COLLATE nocase", "NOT (a AND NOT a)",
    });
    try expectMoved(false, "a", &.{
        "abs(a)",         "a + 1 = 2",  "-a = 1",             "+a",                     "a || 'x' = 1",    "a LIKE 1", "a IS TRUE", "a IS NOT (false COLLATE x)", "CASE a WHEN 1 THEN 1 END", "CASE WHEN a THEN 1 END",
        "CAST(a AS INT)", "a = abs(a)", "a = 1 OR typeof(a)", "(a COLLATE nocase) + 1", "a IN (1, a + 1)", "b",        "a = b",     "count(*)",                   "a OR count(*)",            "id = 1",
        "0",              "false",      "0x0",
    });
    // The value of these is text for sure.
    try expectMoved(true, "s", &.{ "abs(s)", "s || 'x'", "+s", "s IS TRUE", "abs(s COLLATE nocase)", "CASE s WHEN 1 THEN s END", "s LIKE 'x'" });
    try expectMoved(true, "CAST(a AS TEXT), a || b", &.{ "abs(CAST(a AS TEXT))", "+(a || b)" });
    try expectMoved(false, "CAST(a AS INT), d, id, +s", &.{ "abs(CAST(a AS INT))", "abs(d)", "abs(id)", "abs(+s)", "abs(s)" });
    try expectMoved(false, "a || b", &.{"abs((a || b) COLLATE nocase)"});
    // The terms are expressions too, and one in the wrong place is not looked into.
    try expectMoved(true, "a + 1", &.{ "a + 1", "a + 1 = 2", "NOT (a + 1)" });
    try expectMoved(false, "a = 1, a", &.{ "abs(a = 1)", "(a = 1) IS TRUE" });
    try expectMoved(false, "1.5, 'x'", &.{ "abs(1.5)", "length('x')" });
    try expectMoved(true, "a COLLATE binary", &.{ "a = 1", "a COLLATE binary = 1" });
    try expectMoved(false, "a COLLATE binary", &.{ "a COLLATE nocase = 1", "abs(a)" });
}

test "having: the conditions between the outer ANDs are looked at one by one" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][2][]const u8{
        .{ "a = 1 AND count(*) AND b", "((1 AND count(*)) AND 1); (c1 = 1); c2" },
        .{ "z AND a", "((1 AND max(c2)) AND 1); (c1 > 2); c1" },
        .{ "(a = 1 AND count(*)) COLLATE x", "(((c1 = 1) AND count(*)) COLLATE \"x\")" },
        .{ "abs(1) IN ()", "(1 IN ()); abs(1)" },
        .{ "count(*) IN () AND a", "((count(*) IN ()) AND 1); c1" },
        .{ "0 AND count(*) AND a", "((0 AND count(*)) AND 1); c1" },
    }) |case| {
        errdefer std.debug.print("HAVING {s}\n", .{case[0]});
        try testing.expectEqualStrings(case[1], try divideSource(arena, try std.fmt.allocPrint(arena, "SELECT max(b), a > 2 AND max(b) AS z FROM t GROUP BY a, b HAVING {s}", .{case[0]})));
    }
}
