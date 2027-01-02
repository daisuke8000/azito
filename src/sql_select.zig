//! Reads `SELECT` statements into trees, with the same grammar as sqlite3 3.55, and writes a tree back
//! as text.
//!
//! No value is computed, and no name is looked up. So what sqlite3 refuses only after it has read the
//! grammar is read here: a table or column that does not exist, a `*` without a table, a `HAVING` on
//! rows without a group, an `ORDER BY 3` with two columns, or a join of more than 64 tables. Only an
//! `ON` or `USING` after a `NATURAL JOIN` is refused here, because the tree has no place for it.
//!
//! A `SELECT` in parentheses can stand in a `FROM`, where it is read like a table. Such `SELECT`s can be in each other up to
//! `max_select_depth`.
//!
//! These are refused with `error.Unsupported`: every other statement, `WITH`, `VALUES`, subqueries anywhere but in a `FROM`,
//! table-valued functions, `WINDOW`, and what `sql_expression` refuses so. What comes after such a part is
//! not read, so a mistake there is not found.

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
pub const Error = @import("sql_expression.zig").Error || error{
    /// More than `max_selects` are combined in one statement.
    TooManySelects,
};

/// The most `SELECT`s that one statement can combine. This is the default limit of sqlite3.
pub const max_selects = 500;

/// How deep `SELECT`s can be in each other. The one that is the statement itself does not count. How far sqlite3 goes depends on what is written around each of them, and is between 300 and 420 for most.
pub const max_select_depth = 400;

/// One `SELECT` statement. The names in it have no quotes.
pub const Select = struct {
    is_distinct: bool = false,
    /// There is at least one.
    columns: []const Column,
    /// What the rows come from, joined from left to right. Empty if there is no `FROM`.
    from: []const Source = &.{},
    where: ?Expression = null,
    /// Empty if there is no `GROUP BY`.
    group_by: []const Expression = &.{},
    /// This can be there without a `GROUP BY`.
    having: ?Expression = null,
    /// What this one is combined with, from left to right: each operator takes everything before it as its left side. Empty if it stands alone.
    /// None of these has a `rest`, an `order_by`, a `limit`, or `variables` of its own.
    rest: []const Operand = &.{},
    /// This and the rest belong to the whole statement, with everything in `rest`. Empty if there is no `ORDER BY`.
    order_by: []const OrderTerm = &.{},
    limit: ?Limit = null,
    /// Every variable of the statement.
    variables: Variables = .{},

    /// A `SELECT` after another one, and how the two are combined.
    pub const Operand = struct {
        operator: Operator,
        select: Select,
    };

    /// How the rows of two sides are combined. All but `union_all` give each different row only once.
    pub const Operator = enum {
        /// `UNION ALL`: the rows of both sides.
        union_all,
        /// `UNION`: the rows of both sides.
        @"union",
        /// `INTERSECT`: the rows that are on both sides.
        intersect,
        /// `EXCEPT`: the rows of the left side that are not on the right one.
        except,
    };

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
            /// The expression as it is written, for a column without an `alias` of a `SELECT` in a `FROM`, because it can be a name there. null for any other.
            text: ?[]const u8 = null,
        },
    };

    /// One item of a `FROM`, and how it is joined with everything before it in the same list.
    pub const Source = struct {
        /// The first one of a list has nothing before it, so it is always `.inner` there.
        join: Join = .inner,
        object: Object,
        alias: ?[]const u8 = null,
        /// The first one of a list has none.
        condition: Condition = .none,

        /// What gives the rows of the item.
        pub const Object = union(enum) {
            table: Table,
            /// A `SELECT` in parentheses. It has no `variables` of its own.
            select: *const Select,
            /// Two or more in parentheses, which are joined with each other first. Parentheses that change
            /// nothing are not kept: those around the first items of a list, unless a name follows them,
            /// and those around a single item. As in sqlite3, such an item has only the name that follows
            /// the parentheses, so in `a, (b AS c)` it is `b` again.
            group: []const Source,
        };
    };

    /// Which rows a join gives besides the pairs that meet its condition.
    pub const Join = enum {
        /// `,`, `JOIN`, or `INNER JOIN`.
        inner,
        /// `CROSS JOIN`. It has the rows of `inner`, but sqlite3 always reads the left side first.
        cross,
        left,
        right,
        /// `FULL JOIN`, or both `LEFT` and `RIGHT`.
        full,
    };

    /// Which rows of the two sides of a join belong together.
    pub const Condition = union(enum) {
        /// All of them.
        none,
        /// Those with the same values in all columns whose name is on both sides.
        natural,
        on: Expression,
        /// Those with the same values in these columns. There is at least one.
        using: []const []const u8,
    };

    /// A table of a `FROM`.
    pub const Table = struct {
        /// null if no database is given.
        schema: ?[]const u8 = null,
        name: []const u8,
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
        try self.writeAlone(out);
        for (self.rest) |*operand| {
            try out.writeAll(switch (operand.operator) {
                .union_all => " UNION ALL ",
                .@"union" => " UNION ",
                .intersect => " INTERSECT ",
                .except => " EXCEPT ",
            });
            try operand.select.writeAlone(out);
        }
        for (self.order_by, 0..) |*term, i| try out.print("{s}{f} {s} NULLS {s}", .{
            if (i == 0) " ORDER BY " else ", ",        &term.expression,
            if (term.is_descending) "DESC" else "ASC", if (term.nulls == .first) "FIRST" else "LAST",
        });
        if (self.limit) |*limit| {
            try out.print(" LIMIT {f}", .{&limit.count});
            if (limit.offset) |*offset| try out.print(" OFFSET {f}", .{offset});
        }
    }

    /// Writes only what is not about the whole statement.
    fn writeAlone(self: *const Select, out: *Io.Writer) Io.Writer.Error!void {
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
        if (self.from.len > 0) {
            try out.writeAll(" FROM ");
            try writeSources(out, self.from);
        }
        if (self.where) |*where| try out.print(" WHERE {f}", .{where});
        for (self.group_by, 0..) |*term, i| try out.print("{s}{f}", .{ if (i == 0) " GROUP BY " else ", ", term });
        if (self.having) |*having| try out.print(" HAVING {f}", .{having});
    }
};

/// Calls itself for a group and for a `SELECT`, which the parser keeps from being deeper than `max_depth` and `max_select_depth`.
fn writeSources(out: *Io.Writer, sources: []const Select.Source) Io.Writer.Error!void {
    for (sources, 0..) |*source, i| {
        if (i > 0) {
            if (source.condition == .natural) try out.writeAll(" NATURAL");
            try out.writeAll(switch (source.join) {
                .inner => " JOIN ",
                .cross => " CROSS JOIN ",
                .left => " LEFT JOIN ",
                .right => " RIGHT JOIN ",
                .full => " FULL JOIN ",
            });
        }
        switch (source.object) {
            .table => |*table| {
                if (table.schema) |schema| {
                    try writeName(out, schema);
                    try out.writeByte('.');
                }
                try writeName(out, table.name);
            },
            .select => |select| {
                try out.writeByte('(');
                try select.format(out);
                try out.writeByte(')');
            },
            .group => |group| {
                try out.writeByte('(');
                try writeSources(out, group);
                try out.writeByte(')');
            },
        }
        if (source.alias) |alias| try writeAfter(out, " AS ", alias);
        if (source.object == .table) switch (source.object.table.index) {
            .any => {},
            .none => try out.writeAll(" NOT INDEXED"),
            .only => |index| try writeAfter(out, " INDEXED BY ", index),
        };
        switch (source.condition) {
            .none, .natural => {},
            .on => |*condition| try out.print(" ON {f}", .{condition}),
            .using => |names| {
                for (names, 0..) |name, n| try writeAfter(out, if (n == 0) " USING (" else ", ", name);
                try out.writeByte(')');
            },
        }
    }
}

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
            const reason: Error = switch (err) {
                error.TooManySelects => |e| e,
                else => |e| parser.tokens.refine(e),
            };
            if (reason == error.Syntax or reason == error.Unreadable) self.refused = parser.tokens.refusedSpan();
            return reason;
        };
        self.index = parser.tokens.tokenizer.index;
        return select;
    }
};

const Parser = struct {
    tokens: Tokens,
    /// How many `SELECT`s in a `FROM` the current token is in.
    depth: usize = 0,

    /// The words that start a statement which is not read yet.
    const other_statements = [_][]const u8{
        "ALTER",  "ANALYZE", "ATTACH",  "BEGIN",   "COMMIT",  "CREATE",   "DELETE",    "DETACH", "DROP",   "END",  "EXPLAIN",
        "INSERT", "PRAGMA",  "REINDEX", "RELEASE", "REPLACE", "ROLLBACK", "SAVEPOINT", "UPDATE", "VACUUM", "WITH", "VALUES",
    };

    const JoinWord = enum { cross, full, inner, left, natural, outer, right };

    /// The words that can come before a `JOIN`.
    const join_words = std.static_string_map.StaticStringMapWithEql(JoinWord, std.static_string_map.eqlAsciiIgnoreCase).initComptime(.{
        .{ "CROSS", .cross }, .{ "FULL", .full },   .{ "INNER", .inner }, .{ "LEFT", .left }, .{ "NATURAL", .natural },
        .{ "OUTER", .outer }, .{ "RIGHT", .right },
    });

    /// Reads one statement and the `;` after it. Returns null if there is none.
    fn statement(self: *Parser) Error!?Select {
        const tokens = &self.tokens;
        tokens.advance();
        while (tokens.takeTag(.semicolon)) {}
        if (tokens.isAtEnd()) return null;
        if (self.isAtAny(&other_statements)) return error.Unsupported;
        try tokens.expectWord("SELECT");
        // Nothing after the `;` is read, because it belongs to the next statement.
        var result = try self.select();
        result.variables = tokens.variables();
        return result;
    }

    /// Reads what follows the first `SELECT` of a statement, or of parentheses in a `FROM`, up to its end.
    fn select(self: *Parser) Error!Select {
        const tokens = &self.tokens;
        var result = try self.selectAlone();
        // A text can have any number of these, so this does not call itself.
        var rest: std.ArrayList(Select.Operand) = .empty;
        var count: usize = 1;
        // After an `ORDER BY` or `LIMIT`, an operator is a mistake.
        while (self.takeOperator()) |chosen| {
            if (self.isAtAny(&.{"VALUES"})) return error.Unsupported;
            try tokens.expectWord("SELECT");
            const next = try self.selectAlone();
            count += 1;
            // As in sqlite3, a mistake in the grammar is found first, wherever it is.
            if (count <= max_selects) try rest.append(tokens.arena, .{ .operator = chosen, .select = next });
        }
        result.rest = try rest.toOwnedSlice(tokens.arena);
        if (tokens.takeWord("ORDER")) {
            try tokens.expectWord("BY");
            result.order_by = try self.list(Select.OrderTerm, orderTerm);
        }
        if (tokens.takeWord("LIMIT")) result.limit = try self.limit();
        const is_at_end = if (self.depth > 0) tokens.isTag(.right_paren) else tokens.isTag(.semicolon) or tokens.isAtEnd();
        if (!is_at_end) return error.Syntax;
        if (count > max_selects) return error.TooManySelects;
        return result;
    }

    /// Reads the operator between two `SELECT`s. Returns null if there is none.
    fn takeOperator(self: *Parser) ?Select.Operator {
        const tokens = &self.tokens;
        if (tokens.takeWord("UNION")) return if (tokens.takeWord("ALL")) .union_all else .@"union";
        if (tokens.takeWord("INTERSECT")) return .intersect;
        return if (tokens.takeWord("EXCEPT")) .except else null;
    }

    /// Reads what follows a `SELECT`, up to what belongs to the whole statement.
    fn selectAlone(self: *Parser) Error!Select {
        const tokens = &self.tokens;
        const is_distinct = tokens.takeWord("DISTINCT");
        // `ALL` is what happens without it too.
        if (!is_distinct) _ = tokens.takeWord("ALL");
        var result: Select = .{ .is_distinct = is_distinct, .columns = try self.list(Select.Column, column) };

        if (tokens.takeWord("FROM")) result.from = try self.sources();
        if (tokens.takeWord("WHERE")) result.where = try self.expression();
        if (tokens.takeWord("GROUP")) {
            try tokens.expectWord("BY");
            result.group_by = try self.list(Expression, expression);
        }
        if (tokens.takeWord("HAVING")) result.having = try self.expression();
        if (tokens.isAtWindowClause()) return error.Unsupported;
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
        const start = if (tokens.current) |first| first.start else 0;
        const value = try self.expression();
        const source = tokens.tokenizer.source;
        // As in sqlite3, this goes up to the next token, so a comment before that is a part of it.
        const written = source[start..if (tokens.current) |following| following.start else source.len];
        const name = try self.alias();
        const text = if (self.depth > 0 and name == null) std.mem.trimEnd(u8, written, &std.ascii.whitespace) else null;
        return .{ .value = .{ .expression = value, .alias = name, .text = text } };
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

    /// The items of a `FROM`, or of a pair of parentheses in it, up to the current token.
    const SourceList = struct {
        items: std.ArrayList(Select.Source) = .empty,
        /// How the next item is joined with these.
        next: Operator = .{},
        /// 1 more than that of the deepest group in it.
        depth: usize = 1,
    };

    /// What is written between two items.
    const Operator = struct {
        join: Select.Join = .inner,
        is_natural: bool = false,
    };

    /// Reads what follows `FROM`. A text can have any number of parentheses, so this does not call itself.
    fn sources(self: *Parser) Error![]const Select.Source {
        const tokens = &self.tokens;
        const arena = tokens.arena;
        // The lists around the parentheses that are open.
        var outer: std.ArrayList(SourceList) = .empty;
        var current: SourceList = .{};
        while (true) {
            if (tokens.takeTag(.left_paren)) {
                if (!tokens.isSubquery()) {
                    try outer.append(arena, current);
                    current = .{};
                    continue;
                }
                // What is not read yet is a `VALUES` or a `WITH`.
                if (!tokens.takeWord("SELECT")) return error.Unsupported;
                try self.addSelect(&current);
            } else try self.addTable(&current);
            current.next = while (true) {
                if (try self.operator()) |next| break next;
                var around = outer.pop() orelse return current.items.toOwnedSlice(arena);
                try tokens.expect(.right_paren);
                try self.addGroup(&around, &current);
                current = around;
            };
        }
    }

    /// Adds a `SELECT` in parentheses, of which the word itself was just read.
    fn addSelect(self: *Parser, to: *SourceList) Error!void {
        if (self.depth == max_select_depth) return error.TooDeep;
        const tokens = &self.tokens;
        const inner = try tokens.arena.create(Select);
        self.depth += 1;
        inner.* = try self.select();
        self.depth -= 1;
        try tokens.expect(.right_paren);
        try self.addSource(to, .{ .select = inner }, try self.alias());
    }

    fn addTable(self: *Parser, to: *SourceList) Error!void {
        const tokens = &self.tokens;
        var result: Select.Table = .{ .name = try self.takeName() };
        if (tokens.takeTag(.dot)) result = .{ .schema = result.name, .name = try self.takeName() };
        // The arguments of a table-valued function.
        if (tokens.isTag(.left_paren)) return error.Unsupported;
        const other_name = try self.alias();
        if (tokens.takeWord("INDEXED")) {
            try tokens.expectWord("BY");
            result.index = .{ .only = try self.takeName() };
        } else if (tokens.takeWord("NOT")) {
            try tokens.expectWord("INDEXED");
            result.index = .none;
        }
        try self.addSource(to, .{ .table = result }, other_name);
    }

    /// Adds what is in a pair of parentheses, of which the `)` was just read.
    fn addGroup(self: *Parser, to: *SourceList, group: *SourceList) Error!void {
        const other_name = try self.alias();
        if (to.items.items.len == 0 and other_name == null) {
            // If an `ON` or `USING` follows, it is refused as something that cannot come here.
            to.* = group.*;
            return;
        }
        const is_single = group.items.items.len == 1;
        to.depth = @max(to.depth, if (is_single) group.depth else group.depth + 1);
        // sqlite3 has the same limit, because it takes each group for a subquery.
        if (to.depth > max_depth) return error.TooDeep;
        const object: Select.Source.Object = if (is_single) group.items.items[0].object else .{ .group = try group.items.toOwnedSlice(self.tokens.arena) };
        try self.addSource(to, object, other_name);
    }

    /// Reads the condition of an item, and adds the item.
    fn addSource(self: *Parser, to: *SourceList, object: Select.Source.Object, other_name: ?[]const u8) Error!void {
        const tokens = &self.tokens;
        var condition: Select.Condition = if (to.next.is_natural) .natural else .none;
        // Without a join there is nothing to compare, and a `NATURAL` one has its condition already.
        if (to.items.items.len > 0 and condition == .none) {
            if (tokens.takeWord("ON")) {
                condition = .{ .on = try self.expression() };
            } else if (tokens.takeWord("USING")) {
                try tokens.expect(.left_paren);
                condition = .{ .using = try self.list([]const u8, takeName) };
                try tokens.expect(.right_paren);
            }
        }
        try to.items.append(tokens.arena, .{ .join = to.next.join, .object = object, .alias = other_name, .condition = condition });
    }

    /// Reads what is between two items. Returns null if no other item follows.
    fn operator(self: *Parser) Error!?Operator {
        const tokens = &self.tokens;
        if (tokens.takeTag(.comma) or tokens.takeWord("JOIN")) return .{};
        const first = tokens.current orelse return null;
        if (!join_words.has(tokens.slice(first))) return null;

        // Up to three of these words can come in any order, and also more than once.
        var words: std.EnumSet(JoinWord) = .empty;
        var is_known = true;
        var last = first;
        for (0..3) |_| {
            if (!tokens.isAtName()) break;
            last = tokens.current.?;
            if (join_words.get(tokens.slice(last))) |word| words.insert(word) else is_known = false;
            tokens.advance();
        }
        try tokens.expectWord("JOIN");
        // As in sqlite3, a mistake in what comes next is found before one in these words.
        if (!tokens.isAtName() and !tokens.isTag(.left_paren)) return error.Syntax;
        const is_inner = words.contains(.inner) or words.contains(.cross);
        const is_left = words.contains(.left) or words.contains(.full);
        const is_right = words.contains(.right) or words.contains(.full);
        const is_outer = is_left or is_right;
        if (!is_known or (is_inner and (is_outer or words.contains(.outer))) or (words.contains(.outer) and !is_outer)) {
            return tokens.refuse(.{ .tag = .word, .start = first.start, .end = last.end });
        }
        return .{
            .join = if (is_left and is_right) .full else if (is_left) .left else if (is_right) .right else if (words.contains(.cross)) .cross else .inner,
            .is_natural = words.contains(.natural),
        };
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

/// Checks what follows the `FROM` of `source` in the text of its tree, without the quotes, and that the text
/// reads back as the same tree.
fn expectSources(expected: []const u8, source: []const u8) !void {
    errdefer std.debug.print("source: {s}\n", .{source});
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const select = try readOnly(arena.allocator(), source);
    const written = try std.fmt.allocPrint(arena.allocator(), "{f}", .{&select});
    const without_quotes = try std.mem.replaceOwned(u8, arena.allocator(), written, "\"", "");
    try testing.expectEqualStrings(expected, std.mem.cutPrefix(u8, without_quotes, "SELECT 1 FROM ").?);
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

test "sql_select: combined statements" {
    for ([_][2][]const u8{
        .{ "SELECT 1 UNION ALL SELECT 2", "SELECT 1 UNION ALL SELECT 2" },
        .{ "select 1 union select 2 Except select 3 INTERSECT select 4;", "SELECT 1 UNION SELECT 2 EXCEPT SELECT 3 INTERSECT SELECT 4" },
        .{ "SELECT a x FROM t WHERE 1 UNION SELECT ALL * FROM u GROUP BY 1 HAVING 2", "SELECT a AS \"x\" FROM \"t\" WHERE 1 UNION SELECT * FROM \"u\" GROUP BY 1 HAVING 2" },
        // These are about the whole statement.
        .{ "SELECT 1 UNION SELECT DISTINCT ?2 ORDER BY 1 DESC LIMIT ? OFFSET 4", "SELECT 1 UNION SELECT DISTINCT ?2 ORDER BY 1 DESC NULLS LAST LIMIT ?3 OFFSET 4" },
    }) |case| try expectTree(case[1], case[0]);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const select = try readOnly(arena.allocator(), "SELECT 1 UNION SELECT ?5 EXCEPT SELECT 2 ORDER BY 1 LIMIT 3");
    try testing.expectEqual(5, select.variables.count);
    try testing.expectEqual(1, select.order_by.len);
    for (select.rest, [_]Select.Operator{ .@"union", .except }) |operand, operator| {
        try testing.expectEqual(operator, operand.operator);
        try testing.expectEqual(0, operand.select.rest.len + operand.select.order_by.len + operand.select.variables.count);
        try testing.expectEqual(null, operand.select.limit);
    }
}

test "sql_select: only so many SELECTs can be combined" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const repeated: [max_selects - 1][" UNION SELECT 1".len]u8 = @splat(" UNION SELECT 1".*);
    const most = try std.mem.concat(arena.allocator(), u8, &.{ "SELECT 1", @ptrCast(&repeated) });
    try testing.expectEqual(max_selects - 1, (try readOnly(arena.allocator(), most)).rest.len);
    for ([_][]const u8{ " UNION ALL SELECT 1", " EXCEPT SELECT 1 EXCEPT SELECT 1 ORDER BY 1 LIMIT 1;" }) |more| {
        var reader: Reader = .init(arena.allocator(), try std.mem.concat(arena.allocator(), u8, &.{ most, more }));
        for (0..2) |_| try testing.expectError(error.TooManySelects, reader.next());
        try testing.expectEqual(null, reader.refused);
    }
    // A mistake in the grammar counts more.
    try testing.expectError(error.Syntax, readOnly(arena.allocator(), try std.mem.concat(arena.allocator(), u8, &.{ most, " UNION ALL SELECT 1 ORDER BY" })));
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

test "sql_select: a SELECT in a FROM" {
    for ([_][2][]const u8{
        .{ "SELECT 1 FROM (SELECT 2)", "(SELECT 2)" },
        .{ "SELECT 1 FROM (select a from t where b limit 1) x", "(SELECT a FROM t WHERE b LIMIT 1) AS x" },
        .{ "SELECT 1 FROM t, (SELECT 2 UNION SELECT 3 ORDER BY 1) AS x ON 1 LEFT JOIN (SELECT 4) USING (k)", "t JOIN (SELECT 2 UNION SELECT 3 ORDER BY 1 ASC NULLS FIRST) AS x ON 1 LEFT JOIN (SELECT 4) USING (k)" },
        .{ "SELECT 1 FROM (SELECT * FROM (SELECT ?2) NATURAL JOIN u)", "(SELECT * FROM (SELECT ?2) NATURAL JOIN u)" },
        // Parentheses around it change nothing, as with a table.
        .{ "SELECT 1 FROM (((SELECT 2) x))", "(SELECT 2) AS x" },
        .{ "SELECT 1 FROM ((SELECT 2) JOIN (SELECT 3))", "(SELECT 2) JOIN (SELECT 3)" },
        .{ "SELECT 1 FROM t, ((SELECT 2) AS x)", "t JOIN (SELECT 2)" },
        .{ "SELECT 1 FROM t, (u, (SELECT 2))", "t JOIN (u JOIN (SELECT 2))" },
    }) |case| {
        errdefer std.debug.print("source: {s}\n", .{case[0]});
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var sql = case[0];
        // The text of a column is not the same after it was written, but the rest is.
        for (0..2) |_| {
            const select = try readOnly(arena.allocator(), sql);
            sql = try std.fmt.allocPrint(arena.allocator(), "{f}", .{&select});
            try testing.expectEqualStrings(case[1], std.mem.cutPrefix(u8, try std.mem.replaceOwned(u8, arena.allocator(), sql, "\"", ""), "SELECT 1 FROM ").?);
        }
    }
    for ([_][3][]const u8{
        .{ "SELECT 1 FROM (SELECT 2", "", "" },
        .{ "SELECT 1 FROM (SELECT 2 ", ";", ")" },
        .{ "SELECT 1 FROM (SELECT 2) ", "NOT", " INDEXED" },
        .{ "SELECT 1 FROM (SELECT 2) AS x ", "(", "a)" },
        .{ "SELECT 1 FROM (SELECT 2 LIMIT 1 ", "UNION", " SELECT 3)" },
        .{ "SELECT 1 FROM (", ")", "" },
    }) |case| try expectRefusal(error.Syntax, case[0], case[1], case[2]);
}

test "sql_select: the text of a column without a name is kept in a FROM" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const select = try readOnly(arena.allocator(), "SELECT 1+1 FROM (SELECT 1 +  1 , a AS b, c /* d */ FROM t UNION SELECT (2)\n\t, 3, *)");
    try testing.expectEqual(null, select.columns[0].value.text);
    const inner = select.from[0].object.select;
    for (inner.columns, [_]?[]const u8{ "1 +  1", null, "c /* d */" }) |column, expected| try testing.expectEqualDeep(expected, column.value.text);
    for (inner.rest[0].select.columns[0..2], [_][]const u8{ "(2)", "3" }) |column, expected| try testing.expectEqualStrings(expected, column.value.text.?);
}

test "sql_select: SELECTs can be only so deep in each other" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]usize{ max_select_depth, max_select_depth + 1, 50_000 }) |depth| {
        var sql: std.ArrayList(u8) = .empty;
        for (0..depth) |_| try sql.appendSlice(arena.allocator(), "SELECT 1 FROM (");
        try sql.appendSlice(arena.allocator(), "SELECT 2");
        for (0..depth) |_| try sql.appendSlice(arena.allocator(), ")");
        var reader: Reader = .init(arena.allocator(), sql.items);
        if (depth > max_select_depth) try testing.expectError(error.TooDeep, reader.next()) else try testing.expect(try reader.next() != null);
    }
}

test "sql_select: joined tables" {
    for ([_][2][]const u8{
        .{ "SELECT 1 FROM a, b", "a JOIN b" },
        .{ "SELECT 1 FROM a join b", "a JOIN b" },
        .{ "SELECT 1 FROM a, b ON a.k = b.k", "a JOIN b ON (a.k = b.k)" },
        .{ "SELECT 1 FROM a, b USING(k)", "a JOIN b USING (k)" },
        .{ "SELECT 1 FROM a INNER JOIN b USING (k, 'x', [y])", "a JOIN b USING (k, x, y)" },
        .{ "SELECT 1 FROM a CROSS JOIN b ON 1, c", "a CROSS JOIN b ON 1 JOIN c" },
        .{ "SELECT 1 FROM a LEFT JOIN b ON x LEFT OUTER JOIN c ON y", "a LEFT JOIN b ON x LEFT JOIN c ON y" },
        .{ "SELECT 1 FROM a RIGHT JOIN b ON 1 Right Outer JOIN c", "a RIGHT JOIN b ON 1 RIGHT JOIN c" },
        .{ "SELECT 1 FROM a FULL JOIN b FULL OUTER JOIN c USING (k)", "a FULL JOIN b FULL JOIN c USING (k)" },
        .{ "SELECT 1 FROM a NATURAL JOIN b NATURAL LEFT JOIN c", "a NATURAL JOIN b NATURAL LEFT JOIN c" },
        // The words can come in any order, and more than once.
        .{ "SELECT 1 FROM a OUTER LEFT JOIN b LEFT RIGHT JOIN c", "a LEFT JOIN b FULL JOIN c" },
        .{ "SELECT 1 FROM a INNER CROSS JOIN b LEFT LEFT LEFT JOIN c", "a CROSS JOIN b LEFT JOIN c" },
        .{ "SELECT 1 FROM a OUTER RIGHT NATURAL JOIN b INNER NATURAL INNER JOIN c", "a NATURAL RIGHT JOIN b NATURAL JOIN c" },
        // The same words can be names.
        .{ "SELECT 1 FROM left LEFT JOIN right AS inner JOIN cross", "left LEFT JOIN right AS inner JOIN cross" },
        .{ "SELECT 1 FROM a JOIN b ON left LEFT JOIN c", "a JOIN b ON left LEFT JOIN c" },
        .{ "SELECT 1 FROM main.a x NOT INDEXED, b AS y INDEXED BY i ON 1 WHERE 2", "main.a AS x NOT INDEXED JOIN b AS y INDEXED BY i ON 1 WHERE 2" },
        .{ "SELECT 1 FROM a offset, b window ON 1 LIMIT 2", "a AS offset JOIN b AS window ON 1 LIMIT 2" },
    }) |case| try expectSources(case[1], case[0]);
}

test "sql_select: joins in parentheses" {
    for ([_][2][]const u8{
        .{ "SELECT 1 FROM a JOIN (b JOIN c ON x) ON y", "a JOIN (b JOIN c ON x) ON y" },
        .{ "SELECT 1 FROM a LEFT JOIN (b, c) d USING (k), e", "a LEFT JOIN (b JOIN c) AS d USING (k) JOIN e" },
        .{ "SELECT 1 FROM a NATURAL JOIN (b JOIN (c JOIN d) AS e)", "a NATURAL JOIN (b JOIN (c JOIN d) AS e)" },
        // At the start of a list they change nothing, unless there is a name for all of it.
        .{ "SELECT 1 FROM (a JOIN b ON x) LEFT JOIN c", "a JOIN b ON x LEFT JOIN c" },
        .{ "SELECT 1 FROM (((a, b)), c)", "a JOIN b JOIN c" },
        .{ "SELECT 1 FROM (a, b) AS c JOIN d", "(a JOIN b) AS c JOIN d" },
        .{ "SELECT 1 FROM ((a, b) c)", "(a JOIN b) AS c" },
        .{ "SELECT 1 FROM ((a, b) c) d", "(a JOIN b) AS d" },
        .{ "SELECT 1 FROM a, ((b, c), d)", "a JOIN (b JOIN c JOIN d)" },
        // Around a single item, they only take away its name if it is not the first one.
        .{ "SELECT 1 FROM (a)", "a" },
        .{ "SELECT 1 FROM ((main.a AS b NOT INDEXED))", "main.a AS b NOT INDEXED" },
        .{ "SELECT 1 FROM ((a) b) c", "a AS c" },
        .{ "SELECT 1 FROM a, (b AS c), (d e) f ON 1", "a JOIN b JOIN d AS f ON 1" },
        .{ "SELECT 1 FROM a, ((b, c) AS d)", "a JOIN (b JOIN c)" },
        .{ "SELECT 1 FROM a LEFT JOIN (b x INDEXED BY i) USING (k)", "a LEFT JOIN b INDEXED BY i USING (k)" },
        .{ "SELECT 1 FROM (a) over, (b) filter", "a AS over JOIN b AS filter" },
    }) |case| try expectSources(case[1], case[0]);
}

test "sql_select: a mistake in a join is refused with its place" {
    for ([_][3][]const u8{
        .{ "SELECT 1 FROM ", ",", " a" },
        .{ "SELECT 1 FROM a,", "", "" },
        .{ "SELECT 1 FROM a JOIN ", "WHERE", " 1" },
        .{ "SELECT 1 FROM a LEFT b", "", "" },
        .{ "SELECT 1 FROM a LEFT b ", "WHERE", " 1" },
        .{ "SELECT 1 FROM a LEFT OUTER RIGHT ", "LEFT", " JOIN b" },
        .{ "SELECT 1 FROM a x ", "y", " JOIN b" },
        // These words cannot come together.
        .{ "SELECT 1 FROM a ", "OUTER", " JOIN b" },
        .{ "SELECT 1 FROM a ", "INNER OUTER", " JOIN b" },
        .{ "SELECT 1 FROM a ", "NATURAL /**/ outer", " JOIN b" },
        .{ "SELECT 1 FROM a ", "LEFT CROSS", " JOIN b" },
        .{ "SELECT 1 FROM a ", "FULL x INNER", " JOIN (b)" },
        .{ "SELECT 1 FROM a ", "NATURAL \"LEFT\"", " JOIN b" },
        // But a mistake right after them is found first.
        .{ "SELECT 1 FROM a OUTER JOIN ", "1", "" },
        .{ "SELECT 1 FROM a OUTER JOIN", "", "" },
        // Without a join there is nothing to compare, and a `NATURAL` one has its condition already.
        .{ "SELECT 1 FROM a, (b ", "ON", " 1)" },
        .{ "SELECT 1 FROM (a, b) ", "ON", " 1" },
        .{ "SELECT 1 FROM (a, b) AS c ", "USING", " (k)" },
        .{ "SELECT 1 FROM a NATURAL JOIN b ", "ON", " 1" },
        .{ "SELECT 1 FROM a NATURAL LEFT JOIN (b, c) d ", "USING", " (k)" },
        .{ "SELECT 1 FROM a JOIN b ON 1 ", "ON", " 1" },
        .{ "SELECT 1 FROM a JOIN b ON 1 ", "USING", " (k)" },
        .{ "SELECT 1 FROM a JOIN b ON", "", "" },
        .{ "SELECT 1 FROM a JOIN b USING ", "k", "" },
        .{ "SELECT 1 FROM a JOIN b USING (", ")", "" },
        .{ "SELECT 1 FROM a JOIN b USING (b", ".", "k)" },
        .{ "SELECT 1 FROM a JOIN b USING (k", "", "" },
        .{ "SELECT 1 FROM (", ")", "" },
        .{ "SELECT 1 FROM (a", "", "" },
        .{ "SELECT 1 FROM (a, b", ";", ")" },
        .{ "SELECT 1 FROM (a ", "WHERE", " 1)" },
        .{ "SELECT 1 FROM a, b", ")", "" },
        .{ "SELECT 1 FROM (a) ", "NOT", " INDEXED" },
        .{ "SELECT 1 FROM (a, b) ", "over", " (c)" },
    }) |case| try expectRefusal(error.Syntax, case[0], case[1], case[2]);
    try expectRefusal(error.Unreadable, "SELECT 1 FROM a LEFT ", "^", " JOIN b");
    try expectRefusal(error.Unreadable, "SELECT 1 FROM a OUTER JOIN ", "'b", "");
}

test "sql_select: joins in parentheses cannot be deeper than subqueries can be in sqlite3" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][2][]const u8{ .{ "a JOIN (", ")" }, .{ "(", " JOIN a) AS b" } }) |form| {
        errdefer std.debug.print("{s}{s}\n", .{ form[0], form[1] });
        const before = try std.mem.concat(arena, u8, &@as([max_depth][]const u8, @splat(form[0])));
        const after = try std.mem.concat(arena, u8, &@as([max_depth][]const u8, @splat(form[1])));
        const deepest = try std.mem.concat(arena, u8, &.{ "SELECT 1 FROM ", before[form[0].len..], "a, a", after[form[1].len..] });
        const select = try readOnly(arena, deepest);
        const written = try std.fmt.allocPrint(arena, "{f}", .{&select});
        try testing.expectEqualDeep(select, try readOnly(arena, written));
        const too_deep = try std.mem.concat(arena, u8, &.{ "SELECT 1 FROM ", before, "a, a", after });
        try testing.expectError(error.TooDeep, readOnly(arena, too_deep));
    }
    // Parentheses that change nothing do not count.
    const open: [100_000]u8 = @splat('(');
    const close: [open.len]u8 = @splat(')');
    const select = try readOnly(arena, try std.mem.concat(arena, u8, &.{ "SELECT 1 FROM a, ", &open, "b", &close, ", ", &open, "c, d", &close }));
    try testing.expectEqualStrings("SELECT 1 FROM \"a\" JOIN \"b\" JOIN (\"c\" JOIN \"d\")", try std.fmt.allocPrint(arena, "{f}", .{&select}));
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
        .{ "SELECT 1 UNION SELECT 2 ORDER BY 1 ", "INTERSECT", " SELECT 3" },
        .{ "SELECT 1 UNION ", "", "" },
        .{ "SELECT 1 UNION ALL ", "ALL", " SELECT 2" },
        .{ "SELECT 1 UNION ", "DISTINCT", " SELECT 2" },
        .{ "SELECT 1 EXCEPT ", "ALL", " SELECT 2" },
        .{ "SELECT 1 INTERSECT ", "ALL", " SELECT 2" },
        .{ "SELECT 1 UNION ", "(", "SELECT 2)" },
        .{ "SELECT 1 UNION ", "WITH", " a AS (SELECT 1) SELECT 2" },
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
        "SELECT 1 FROM (SELECT (SELECT 2))",       "SELECT 1 FROM ((VALUES (1)))",     "SELECT 1 FROM main.f(2)",               "SELECT 1 FROM t, (with a AS (SELECT 1) SELECT 2)", "SELECT 1 FROM t JOIN f(2)",                "SELECT 1 FROM t JOIN u ON (SELECT 1)",
        "SELECT (SELECT 1)",                       "SELECT 1 WHERE EXISTS (SELECT 1)", "SELECT 1 FROM t WHERE a IN (SELECT 2)", "WITH a AS (SELECT 1) SELECT 2",                    "SELECT 1 UNION VALUES (2)",                "SELECT 1 FROM t UNION ALL SELECT (SELECT 2)",
        "SELECT 1 EXCEPT SELECT 2 WINDOW w AS ()", "SELECT count(*) OVER () FROM t",   "SELECT count(*) OVER w FROM t",         "SELECT 1 WINDOW w AS ()",                          "SELECT 1 FROM t WINDOW w AS (ORDER BY a)", "SELECT @a",
        "VALUES (1)",                              "INSERT INTO t VALUES (1)",         "CREATE TABLE t(a)",                     "EXPLAIN SELECT 1",                                 "pragma user_version",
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
        const result = readOnly(failing.allocator(), "SELECT \"a\".*, 1 \"b\" FROM \"t\" \"u\" INDEXED BY \"i\" GROUP BY 1 + 2 UNION SELECT 1, 2 ORDER BY 3 LIMIT 4");
        if (!failing.has_induced_failure) {
            _ = try result;
            break;
        }
        try testing.expectError(error.OutOfMemory, result);
    }
    try testing.expect(count > 10);
}

test "sql_select: running out of memory in a join is reported without a leak" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator) !void {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            _ = try readOnly(arena.allocator(), "SELECT 1 FROM ((a) JOIN b USING (c, d)) \"e\" LEFT JOIN (f, g ON 1 + 2) h ON 3");
        }
    }.run, .{});
    // Without an arena in between, every single allocation of the parser fails once.
    var buffer: [64 * 1024]u8 = undefined;
    var count: usize = 0;
    while (true) : (count += 1) {
        var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
        var failing: testing.FailingAllocator = .init(fixed.allocator(), .{ .fail_index = count });
        const result = readOnly(failing.allocator(), "SELECT 1 FROM (a JOIN b USING (c)) \"d\", (e, f ON 1 + 2) ON 3");
        if (!failing.has_induced_failure) {
            _ = try result;
            break;
        }
        try testing.expectError(error.OutOfMemory, result);
    }
    try testing.expect(count > 10);
}
