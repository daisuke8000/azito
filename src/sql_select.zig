//! Reads `SELECT` statements on at most one table into trees, with the same grammar as sqlite3 3.55,
//! and writes a tree back as text.
//!
//! No value is computed, and no name is looked up. So what sqlite3 refuses only after it has read the
//! grammar is read here: a table or column that does not exist, a `*` without a table, a `HAVING` on
//! rows without a group, or an `ORDER BY 3` with two columns.
//!
//! These are refused with `error.Unsupported`: every other statement, `WITH`, `VALUES`, joins,
//! subqueries, anything in parentheses after `FROM`, table-valued functions, `UNION`, `EXCEPT`,
//! `INTERSECT`, `WINDOW`, and what `sql_expression` refuses so. What comes after such a part is not
//! read, so a mistake there is not found.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const dequote = @import("create_table.zig").dequote;
const Expression = @import("sql_expression.zig").Expression;
const max_depth = @import("sql_expression.zig").max_depth;
const Span = @import("sql_token.zig").Span;
const Tokens = @import("sql_expression.zig").Parser;
const Variables = @import("sql_expression.zig").Variables;
const writeQuoted = @import("sql_expression.zig").writeQuoted;
const testing = std.testing;

/// The errors of reading a statement. `error.Syntax` and `error.Unreadable` are about the text at
/// `Reader.refused`.
pub const Error = @import("sql_expression.zig").Error;

/// One `SELECT` statement. The names in it have no quotes.
pub const Select = struct {
    is_distinct: bool = false,
    /// There is at least one.
    columns: []const Column,
    /// null if there is no `FROM`.
    table: ?Table = null,
    where: ?Expression = null,
    /// Empty if there is no `GROUP BY`.
    group_by: []const Expression = &.{},
    /// This can be there without a `GROUP BY`.
    having: ?Expression = null,
    /// Empty if there is no `ORDER BY`.
    order_by: []const OrderTerm = &.{},
    limit: ?Limit = null,
    /// Every variable of the statement.
    variables: Variables = .{},

    /// What stands for one or more columns of the result.
    pub const Column = union(enum) {
        /// `*`
        all,
        /// `table.*`
        all_of: []const u8,
        value: struct {
            expression: Expression,
            /// null if no name is given.
            alias: ?[]const u8 = null,
        },
    };

    /// The table that the rows come from.
    pub const Table = struct {
        /// null if no database is given.
        schema: ?[]const u8 = null,
        name: []const u8,
        alias: ?[]const u8 = null,
        index: IndexChoice = .any,
    };

    /// Which index can be used to find the rows.
    pub const IndexChoice = union(enum) {
        any,
        /// `NOT INDEXED`. The rowid can still be used.
        none,
        /// `INDEXED BY name`. The statement fails if this index cannot be used.
        only: []const u8,
    };

    /// One term of `ORDER BY`.
    pub const OrderTerm = struct {
        expression: Expression,
        is_descending: bool = false,
        /// Where NULL goes. Without `NULLS`, it is the smallest value: first, or last with `DESC`.
        nulls: enum { first, last } = .first,
    };

    /// How many rows to return. A negative `count` is no limit, and a negative `offset` skips nothing.
    pub const Limit = struct {
        count: Expression,
        /// How many rows to skip before that. null if it is not given.
        offset: ?Expression = null,
    };

    /// Writes SQL that reads back as the same tree, except that a variable has only its number and no name.
    pub fn format(self: *const Select, out: *Io.Writer) Io.Writer.Error!void {
        try out.writeAll(if (self.is_distinct) "SELECT DISTINCT " else "SELECT ");
        for (self.columns, 0..) |*column, i| {
            if (i > 0) try out.writeAll(", ");
            switch (column.*) {
                .all => try out.writeByte('*'),
                .all_of => |table| {
                    try writeName(out, table);
                    try out.writeAll(".*");
                },
                .value => |*value| {
                    try value.expression.format(out);
                    if (value.alias) |alias| try writeAfter(out, " AS ", alias);
                },
            }
        }
        if (self.table) |table| {
            try out.writeAll(" FROM ");
            if (table.schema) |schema| {
                try writeName(out, schema);
                try out.writeByte('.');
            }
            try writeName(out, table.name);
            if (table.alias) |alias| try writeAfter(out, " AS ", alias);
            switch (table.index) {
                .any => {},
                .none => try out.writeAll(" NOT INDEXED"),
                .only => |index| try writeAfter(out, " INDEXED BY ", index),
            }
        }
        if (self.where) |*where| try out.print(" WHERE {f}", .{where});
        for (self.group_by, 0..) |*term, i| try out.print("{s}{f}", .{ if (i == 0) " GROUP BY " else ", ", term });
        if (self.having) |*having| try out.print(" HAVING {f}", .{having});
        for (self.order_by, 0..) |*term, i| try out.print("{s}{f} {s} NULLS {s}", .{
            if (i == 0) " ORDER BY " else ", ",        &term.expression,
            if (term.is_descending) "DESC" else "ASC", if (term.nulls == .first) "FIRST" else "LAST",
        });
        if (self.limit) |*limit| {
            try out.print(" LIMIT {f}", .{&limit.count});
            if (limit.offset) |*offset| try out.print(" OFFSET {f}", .{offset});
        }
    }
};

fn writeName(out: *Io.Writer, name: []const u8) Io.Writer.Error!void {
    try writeQuoted(out, '"', name);
}

fn writeAfter(out: *Io.Writer, words: []const u8, name: []const u8) Io.Writer.Error!void {
    try out.writeAll(words);
    try writeName(out, name);
}

/// Reads the statements of a text one by one.
pub const Reader = struct {
    arena: Allocator,
    source: []const u8,
    /// Where the next statement starts.
    index: usize = 0,
    /// The part of `source` that does not follow the grammar, if the last `next` returned
    /// `error.Syntax`, or that cannot be read, if it returned `error.Unreadable`. It is empty and at the
    /// end if something is missing there. null after anything else.
    refused: ?Span = null,

    /// As in sqlite3, `source` ends at the first NUL. The trees are owned by `arena` and also point into
    /// `source`.
    pub fn init(arena: Allocator, source: []const u8) Reader {
        return .{ .arena = arena, .source = source[0 .. std.mem.findScalar(u8, source, 0) orelse source.len] };
    }

    /// Returns the next statement, or null if there are no more. Empty ones are skipped. The statements
    /// after it are not looked at yet. After an error, calling this again gives the same error.
    pub fn next(self: *Reader) Error!?Select {
        self.refused = null;
        var parser: Parser = .{ .tokens = .{
            .arena = self.arena,
            .tokenizer = .{ .source = self.source, .index = self.index },
        } };
        const select = parser.statement() catch |err| {
            const reason = parser.tokens.refine(err);
            if (reason == error.Syntax or reason == error.Unreadable) self.refused = parser.tokens.refusedSpan();
            return reason;
        };
        self.index = parser.tokens.tokenizer.index;
        return select;
    }
};

const Parser = struct {
    tokens: Tokens,

    /// The words that start a statement which is not read yet.
    const other_statements = [_][]const u8{
        "ALTER",  "ANALYZE", "ATTACH",  "BEGIN",   "COMMIT",  "CREATE",   "DELETE",    "DETACH", "DROP",   "END",  "EXPLAIN",
        "INSERT", "PRAGMA",  "REINDEX", "RELEASE", "REPLACE", "ROLLBACK", "SAVEPOINT", "UPDATE", "VACUUM", "WITH", "VALUES",
    };

    /// Reads one statement and the `;` after it. Returns null if there is none.
    fn statement(self: *Parser) Error!?Select {
        const tokens = &self.tokens;
        tokens.advance();
        while (tokens.takeTag(.semicolon)) {}
        if (tokens.isAtEnd()) return null;
        if (self.isAtAny(&other_statements)) return error.Unsupported;
        try tokens.expectWord("SELECT");
        const result = try self.select();
        // Nothing after the `;` is read, because it belongs to the next statement.
        if (!tokens.isTag(.semicolon) and !tokens.isAtEnd()) return error.Syntax;
        return result;
    }

    /// Reads what follows `SELECT`.
    fn select(self: *Parser) Error!Select {
        const tokens = &self.tokens;
        const is_distinct = tokens.takeWord("DISTINCT");
        // `ALL` is what happens without it too.
        if (!is_distinct) _ = tokens.takeWord("ALL");
        var result: Select = .{ .is_distinct = is_distinct, .columns = try self.list(Select.Column, column) };

        if (tokens.takeWord("FROM")) result.table = try self.table();
        if (tokens.takeWord("WHERE")) result.where = try self.expression();
        if (tokens.takeWord("GROUP")) {
            try tokens.expectWord("BY");
            result.group_by = try self.list(Expression, expression);
        }
        if (tokens.takeWord("HAVING")) result.having = try self.expression();
        if (tokens.isAtWindowClause()) return error.Unsupported;
        // After an `ORDER BY` or `LIMIT`, these are a mistake.
        if (self.isAtAny(&.{ "UNION", "EXCEPT", "INTERSECT" })) return error.Unsupported;
        if (tokens.takeWord("ORDER")) {
            try tokens.expectWord("BY");
            result.order_by = try self.list(Select.OrderTerm, orderTerm);
        }
        if (tokens.takeWord("LIMIT")) result.limit = try self.limit();
        result.variables = tokens.variables();
        return result;
    }

    fn column(self: *Parser) Error!Select.Column {
        const tokens = &self.tokens;
        if (tokens.takeTag(.star)) return .all;
        if (self.isAtAllOf()) {
            const name = try self.takeName();
            _ = tokens.takeTag(.dot);
            _ = tokens.takeTag(.star);
            return .{ .all_of = name };
        }
        const value = try self.expression();
        return .{ .value = .{ .expression = value, .alias = try self.alias() } };
    }

    /// Whether `table.*` starts at the current token.
    fn isAtAllOf(self: *const Parser) bool {
        const tokens = &self.tokens;
        const dot = tokens.peek(1) orelse return false;
        if (dot.tag != .dot or !tokens.isAtName()) return false;
        const star = tokens.peek(2) orelse return false;
        // Where an expression can start, these words are never a name.
        return star.tag == .star and !self.isAtAny(&.{ "CAST", "RAISE", "CURRENT_DATE", "CURRENT_TIME", "CURRENT_TIMESTAMP" });
    }

    /// Reads what follows `FROM`.
    fn table(self: *Parser) Error!Select.Table {
        const tokens = &self.tokens;
        // A subquery, a join, or a table.
        if (tokens.isTag(.left_paren)) return error.Unsupported;
        var result: Select.Table = .{ .name = try self.takeName() };
        if (tokens.takeTag(.dot)) result = .{ .schema = result.name, .name = try self.takeName() };
        // The arguments of a table-valued function.
        if (tokens.isTag(.left_paren)) return error.Unsupported;
        result.alias = try self.alias();
        if (tokens.takeWord("INDEXED")) {
            try tokens.expectWord("BY");
            result.index = .{ .only = try self.takeName() };
        } else if (tokens.takeWord("NOT")) {
            try tokens.expectWord("INDEXED");
            result.index = .none;
        }
        const is_join = tokens.isTag(.comma) or
            self.isAtAny(&.{ "JOIN", "CROSS", "FULL", "INNER", "LEFT", "NATURAL", "OUTER", "RIGHT" });
        return if (is_join) error.Unsupported else result;
    }

    /// Reads the other name of a column or table, if there is one.
    fn alias(self: *Parser) Error!?[]const u8 {
        const tokens = &self.tokens;
        if (tokens.takeWord("AS")) return try self.takeName();
        if (!tokens.isAtPlainName() or tokens.isAtFilterOrOver()) return null;
        return try self.takeName();
    }

    fn orderTerm(self: *Parser) Error!Select.OrderTerm {
        const tokens = &self.tokens;
        const value = try self.expression();
        const is_descending = tokens.takeWord("DESC");
        if (!is_descending) _ = tokens.takeWord("ASC");
        var result: Select.OrderTerm = .{
            .expression = value,
            .is_descending = is_descending,
            .nulls = if (is_descending) .last else .first,
        };
        if (tokens.takeWord("NULLS")) {
            if (tokens.takeWord("FIRST")) {
                result.nulls = .first;
            } else {
                try tokens.expectWord("LAST");
                result.nulls = .last;
            }
        }
        return result;
    }

    /// Reads what follows `LIMIT`.
    fn limit(self: *Parser) Error!Select.Limit {
        const first = try self.limitValue();
        if (self.tokens.takeWord("OFFSET")) return .{ .count = first, .offset = try self.limitValue() };
        // In this form, the offset comes first.
        if (self.tokens.takeTag(.comma)) return .{ .offset = first, .count = try self.limitValue() };
        return .{ .count = first };
    }

    /// In sqlite3, a `LIMIT` is an operator above its values, so it adds 1 to the depth.
    fn limitValue(self: *Parser) Error!Expression {
        const operand = try self.tokens.read();
        return if (operand.depth >= max_depth) error.TooDeep else operand.expression;
    }

    fn expression(self: *Parser) Error!Expression {
        return (try self.tokens.read()).expression;
    }

    /// Reads one or more items with a comma between them.
    fn list(self: *Parser, comptime Item: type, comptime readItem: fn (*Parser) Error!Item) Error![]const Item {
        const arena = self.tokens.arena;
        var items: std.ArrayList(Item) = .empty;
        try items.append(arena, try readItem(self));
        while (self.tokens.takeTag(.comma)) try items.append(arena, try readItem(self));
        return items.toOwnedSlice(arena);
    }

    fn takeName(self: *Parser) Error![]const u8 {
        const tokens = &self.tokens;
        if (!tokens.isAtName()) return error.Syntax;
        const name = try dequote(tokens.arena, tokens.slice(tokens.current.?));
        tokens.advance();
        return name;
    }

    fn isAtAny(self: *const Parser, words: []const []const u8) bool {
        for (words) |word| if (self.tokens.isWord(word)) return true;
        return false;
    }
};

/// Checks the tree of `source`, which holds one statement, by its text, and that the text reads back as
/// the same tree.
fn expectTree(expected: []const u8, source: []const u8) !void {
    errdefer std.debug.print("source: {s}\n", .{source});
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const select = try readOnly(arena.allocator(), source);
    const written = try std.fmt.allocPrint(arena.allocator(), "{f}", .{&select});
    try testing.expectEqualStrings(expected, written);
    try testing.expectEqualDeep(select, try readOnly(arena.allocator(), written));
}

/// Reads the only statement of `source`.
fn readOnly(arena: Allocator, source: []const u8) !Select {
    var reader: Reader = .init(arena, source);
    const select = try reader.next() orelse return error.NoStatement;
    try testing.expectEqual(null, try reader.next());
    return select;
}

/// Checks that the first statement of `source` is refused at the text `refused`, which starts after
/// `before`.
fn expectRefusal(expected: Error, before: []const u8, refused: []const u8, after: []const u8) !void {
    const source = try std.mem.concat(testing.allocator, u8, &.{ before, refused, after });
    defer testing.allocator.free(source);
    errdefer std.debug.print("source: {s}\n", .{source});
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var reader: Reader = .init(arena.allocator(), source);
    // The second time gives the same.
    for (0..2) |_| {
        try testing.expectError(expected, reader.next());
        try testing.expectEqualDeep(@as(?Span, .{ .start = before.len, .end = before.len + refused.len }), reader.refused);
    }
}

test "sql_select: columns and their names" {
    for ([_][2][]const u8{
        .{ "SELECT 1", "SELECT 1" },
        .{ "select all 1, a + 1 As b;", "SELECT 1, (a + 1) AS \"b\"" },
        .{ "SELECT 1 x, 2 \"y z\", 3 'q', 4 [a\"b]", "SELECT 1 AS \"x\", 2 AS \"y z\", 3 AS \"q\", 4 AS \"a\"\"b\"" },
        .{ "SELECT DISTINCT *, t.*, 't u'.*, a.b.c FROM t", "SELECT DISTINCT *, \"t\".*, \"t u\".*, a.b.c FROM \"t\"" },
        .{ "SELECT * , 2 * 3 FROM t", "SELECT *, (2 * 3) FROM \"t\"" },
        .{ "SELECT left.*, with.* FROM t AS left", "SELECT \"left\".*, \"with\".* FROM \"t\" AS \"left\"" },
        .{ "SELECT 1 AS left, 2 AS indexed, 3 offset", "SELECT 1 AS \"left\", 2 AS \"indexed\", 3 AS \"offset\"" },
        // These words end no expression here, so each is a name.
        .{ "SELECT 1 END, CASE WHEN 1 THEN 2 END end", "SELECT 1 AS \"END\", CASE WHEN 1 THEN 2 END AS \"end\"" },
        .{ "SELECT f(1) over, f(1) filter, (1) over, 1 window", "SELECT f(1) AS \"over\", f(1) AS \"filter\", 1 AS \"over\", 1 AS \"window\"" },
        .{ "SELECT 1 WHERE 0 LIMIT 1", "SELECT 1 WHERE 0 LIMIT 1" },
    }) |case| try expectTree(case[1], case[0]);
}

test "sql_select: the table" {
    for ([_][2][]const u8{
        .{ "SELECT a FROM main . 't' u", "SELECT a FROM \"main\".\"t\" AS \"u\"" },
        .{ "SELECT a FROM t NOT INDEXED", "SELECT a FROM \"t\" NOT INDEXED" },
        .{ "SELECT a FROM t AS indexed INDEXED BY i WHERE 1", "SELECT a FROM \"t\" AS \"indexed\" INDEXED BY \"i\" WHERE 1" },
        .{ "SELECT a FROM t offset", "SELECT a FROM \"t\" AS \"offset\"" },
        .{ "SELECT a FROM t like LIMIT 1", "SELECT a FROM \"t\" AS \"like\" LIMIT 1" },
        .{ "SELECT a FROM t window WHERE 1", "SELECT a FROM \"t\" AS \"window\" WHERE 1" },
    }) |case| try expectTree(case[1], case[0]);
}

test "sql_select: groups, order and limit" {
    for ([_][2][]const u8{
        .{
            "SELECT a, count(*) FROM t WHERE a > 1 AND b GROUP BY a, b + 1 HAVING count(*) > 1 ORDER BY 2, a LIMIT 3 OFFSET 4",
            "SELECT a, count(*) FROM \"t\" WHERE ((a > 1) AND b) GROUP BY a, (b + 1) HAVING (count(*) > 1) " ++
                "ORDER BY 2 ASC NULLS FIRST, a ASC NULLS FIRST LIMIT 3 OFFSET 4",
        },
        .{ "SELECT count(*) FROM t HAVING 1", "SELECT count(*) FROM \"t\" HAVING 1" },
        .{
            "SELECT a FROM t ORDER BY a DESC, b ASC NULLS LAST, c DESC NULLS FIRST, d COLLATE nocase NULLS LAST",
            "SELECT a FROM \"t\" ORDER BY a DESC NULLS LAST, b ASC NULLS LAST, c DESC NULLS FIRST, (d COLLATE \"nocase\") ASC NULLS LAST",
        },
        // Only with a comma, the offset comes first.
        .{ "SELECT a FROM t LIMIT 1, 2", "SELECT a FROM \"t\" LIMIT 2 OFFSET 1" },
        .{ "SELECT a FROM t LIMIT 1 + 1 OFFSET -1", "SELECT a FROM \"t\" LIMIT (1 + 1) OFFSET (-1)" },
    }) |case| try expectTree(case[1], case[0]);
}

test "sql_select: variables are numbered in the order of the text" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // The offset is written before the count here.
    const select = try readOnly(arena.allocator(), "SELECT :b, ? FROM t WHERE :a GROUP BY ?9 HAVING :b ORDER BY ? LIMIT ?, :c");
    try testing.expectEqualStrings(
        "SELECT ?1, ?2 FROM \"t\" WHERE ?3 GROUP BY ?9 HAVING ?1 ORDER BY ?10 ASC NULLS FIRST LIMIT ?12 OFFSET ?11",
        try std.fmt.allocPrint(arena.allocator(), "{f}", .{&select}),
    );
    try testing.expectEqual(12, select.variables.count);
    for ([_]struct { []const u8, ?u32 }{ .{ ":a", 3 }, .{ ":b", 1 }, .{ ":c", 12 }, .{ ":A", null }, .{ "a", null }, .{ "?9", null }, .{ "", null } }) |case| {
        try testing.expectEqual(case[1], select.variables.find(case[0]));
    }
    // Each statement has its own.
    var reader: Reader = .init(arena.allocator(), "SELECT ?; SELECT 1; SELECT ?");
    for ([_]u32{ 1, 0, 1 }) |count| try testing.expectEqual(count, (try reader.next()).?.variables.count);
}

test "sql_select: statements are read one by one" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var reader: Reader = .init(arena.allocator(), " ;; SELECT 1; /* a */ ; SELECT 2 -- b\n; SELECT 3 ) ' ;\x00'");
    for ([_][]const u8{ "SELECT 1", "SELECT 2" }) |expected| {
        const select = (try reader.next()).?;
        try testing.expectEqualStrings(expected, try std.fmt.allocPrint(arena.allocator(), "{f}", .{&select}));
        try testing.expectEqual(null, reader.refused);
    }
    // The mistake in the third did not get in the way of the ones before it. The open quote after it is not reached.
    try testing.expectError(error.Syntax, reader.next());
    try testing.expectEqualStrings(")", reader.source[reader.refused.?.start..reader.refused.?.end]);

    for ([_][]const u8{ "", " ", ";", " ; -- a", "\x00SELECT" }) |source| {
        reader = .init(arena.allocator(), source);
        for (0..2) |_| try testing.expectEqual(null, try reader.next());
    }
}

test "sql_select: a mistake in the grammar is refused with its place" {
    for ([_][3][]const u8{
        .{ "SELECT id FROM t OFFSET ", "1", "" },
        .{ "SELECT 1,", ";", "" },
        .{ "SELECT", ";", "" },
        .{ "SELECT", "", "" },
        .{ "SELECT 1, ", "", "" },
        .{ "SELECT id, ", "FROM", " t" },
        .{ "", "FROM", " t" },
        .{ "; ", "foo", " 1" },
        .{ "SELECT DISTINCT ", "ALL", " 1" },
        .{ "SELECT 1 x ", "y", "" },
        .{ "SELECT 1 ", "left", "" },
        .{ "SELECT * ", "x", " FROM t" },
        .{ "SELECT main.t.", "*", " FROM t" },
        .{ "SELECT cast", ".", "* FROM t" },
        .{ "SELECT 1 ", ")", "" },
        .{ "SELECT (1 ", "", "" },
        .{ "SELECT (1) ", "over", " (x)" },
        .{ "SELECT 1 ", "THEN", " 2" },
        // With a name and an `AS` after it, this word starts a clause.
        .{ "SELECT 1, ", "window", " \"b\" AS c" },
        .{ "SELECT 1 ", "ESCAPE", " 2" },
        .{ "SELECT CASE 1 ", "END", "" },
        .{ "SELECT f(1 ", "AS", " x)" },
        .{ "SELECT CAST(1", ")", " x" },
        .{ "SELECT 1 FROM ", "WHERE", " 1" },
        .{ "SELECT 1 FROM main.t", ".", "a" },
        .{ "SELECT 1 FROM t ", "ON", " 1" },
        .{ "SELECT 1 FROM t ", "USING", " (a)" },
        .{ "SELECT 1 FROM t NOT ", "x", "" },
        .{ "SELECT 1 FROM t INDEXED ", "i", "" },
        .{ "SELECT 1 FROM t NOT INDEXED ", "x", "" },
        .{ "SELECT 1 FROM t WHERE ", "", "" },
        .{ "SELECT 1 FROM t WHERE 1 ", "x", "" },
        .{ "SELECT 1 FROM t GROUP ", "a", "" },
        .{ "SELECT 1 FROM t GROUP BY a ", "DESC", "" },
        .{ "SELECT 1 FROM t HAVING 1 ", "GROUP", " BY a" },
        .{ "SELECT 1 FROM t ORDER BY a ", "FIRST", "" },
        .{ "SELECT 1 FROM t ORDER BY a NULLS ", "", "" },
        .{ "SELECT 1 FROM t LIMIT 1 ", "ORDER", " BY a" },
        .{ "SELECT 1 LIMIT 1, 2 ", "OFFSET", " 3" },
        .{ "SELECT 1 LIMIT 1, 2", ",", " 3" },
        // sqlite3 says that the `ORDER BY` or `LIMIT` has to come after it.
        .{ "SELECT 1 ORDER BY 1 ", "UNION", " SELECT 2" },
        .{ "SELECT 1 LIMIT 1 ", "EXCEPT", " SELECT 2" },
    }) |case| try expectRefusal(error.Syntax, case[0], case[1], case[2]);
}

test "sql_select: text that cannot be split is refused with its place" {
    for ([_][3][]const u8{
        .{ "", "'a", "" },
        .{ "SELECT ", "'a", "" },
        .{ "SELECT 1 ", "^", " 2" },
        .{ "SELECT 1 AS ", "\"a", "" },
        .{ "SELECT 1 FROM t LIMIT ", "1__0", "" },
        .{ "SELECT ", "12ab", " FROM" },
        .{ "SELECT 1 FROM t WHERE (1 ", "!", " 2)" },
    }) |case| try expectRefusal(error.Unreadable, case[0], case[1], case[2]);
}

test "sql_select: what is not read yet is refused as such" {
    for ([_][]const u8{
        "SELECT 1 FROM t, u",               "SELECT 1 FROM t JOIN u",           "SELECT 1 FROM t AS a LEFT JOIN u ON 1",
        "SELECT 1 FROM t NATURAL JOIN u",   "SELECT 1 FROM t cross JOIN u",     "SELECT 1 FROM t NOT INDEXED JOIN u",
        "SELECT 1 FROM (SELECT 2)",         "SELECT 1 FROM (t)",                "SELECT 1 FROM main.f(2)",
        "SELECT (SELECT 1)",                "SELECT 1 WHERE EXISTS (SELECT 1)", "SELECT 1 FROM t WHERE a IN (SELECT 2)",
        "WITH a AS (SELECT 1) SELECT 2",    "SELECT 1 UNION SELECT 2",          "SELECT 1 FROM t UNION ALL SELECT 2",
        "SELECT 1 WHERE 1 EXCEPT SELECT 2", "SELECT 1 INTERSECT SELECT 2",      "SELECT count(*) OVER () FROM t",
        "SELECT count(*) OVER w FROM t",    "SELECT 1 WINDOW w AS ()",          "SELECT 1 FROM t WINDOW w AS (ORDER BY a)",
        "SELECT @a",                        "VALUES (1)",                       "INSERT INTO t VALUES (1)",
        "CREATE TABLE t(a)",                "EXPLAIN SELECT 1",                 "pragma user_version",
    }) |source| {
        errdefer std.debug.print("source: {s}\n", .{source});
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var reader: Reader = .init(arena.allocator(), source);
        try testing.expectError(error.Unsupported, reader.next());
        try testing.expectEqual(null, reader.refused);
    }
}

test "sql_select: a value of LIMIT cannot be as deep as any other expression" {
    const signs: [max_depth - 1]u8 = @splat('~');
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "SELECT ", "SELECT 1 WHERE ", "SELECT 1 ORDER BY ", "SELECT 1 LIMIT ", "SELECT 1 LIMIT 1 OFFSET ", "SELECT 1 LIMIT 1, " }, 0..) |before, i| {
        errdefer std.debug.print("before: {s}\n", .{before});
        const deepest = if (i < 3) signs.len else signs.len - 1;
        _ = try readOnly(arena.allocator(), try std.mem.concat(arena.allocator(), u8, &.{ before, signs[0..deepest], "1" }));
        const source = try std.mem.concat(arena.allocator(), u8, &.{ before, "~", signs[0..deepest], "1" });
        try testing.expectError(error.TooDeep, readOnly(arena.allocator(), source));
    }
}

test "sql_select: running out of memory is reported without a leak" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator) !void {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            _ = try readOnly(arena.allocator(), "SELECT \"a\"\"b\".*, a \"c\" FROM \"t\" 'u' WHERE 1 GROUP BY a, b HAVING 2 ORDER BY a, b LIMIT 1, 2");
        }
    }.run, .{});
    // Without an arena in between, every single allocation of the parser fails once.
    var buffer: [64 * 1024]u8 = undefined;
    var count: usize = 0;
    while (true) : (count += 1) {
        var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
        var failing: testing.FailingAllocator = .init(fixed.allocator(), .{ .fail_index = count });
        const result = readOnly(failing.allocator(), "SELECT \"a\".*, 1 \"b\" FROM \"t\" \"u\" INDEXED BY \"i\" GROUP BY 1 + 2 ORDER BY 3 LIMIT 4");
        if (!failing.has_induced_failure) {
            _ = try result;
            break;
        }
        try testing.expectError(error.OutOfMemory, result);
    }
    try testing.expect(count > 10);
}
