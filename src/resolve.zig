//! Finds what the names in a `SELECT` statement stand for: a column of one of its tables, the rowid of one, or
//! another column of the result. The rules are those of sqlite3 3.55.
//!
//! A `SELECT` in a `FROM` is like a table whose columns are those of its result. `subquery.zig` tells what these are. It is either a table of `Query.tables`, whose rows somebody else has to find, or its own tables
//! take its place there. Then a name for one of its columns stands for the expression of that, and its conditions count as part of the `WHERE`. `isInlined` tells when.
//!
//! A name that more than one table has is refused, unless a `USING` or a `NATURAL JOIN` makes one column of them. Joins in
//! parentheses that sqlite3 takes for a table of their own are not supported.
//!
//! No value is computed. Whether there is such a function or collation is left to whoever computes them. An alias
//! or a number that stands for an aggregate function is refused where there can be none. sqlite3 lets some of
//! those pass if it finds out that the value does not matter, as in `n OR 1`.
//!
//! An aggregate function itself is refused here only where sqlite3 does it while it looks up the names. In a
//! `WHERE` beside a result with an aggregate function, and in an `ORDER BY`, it does so later, and only if the
//! value matters. That is left to whoever computes them too.
//!
//! A name in double quotes that nothing has is refused too. Depending on how it was built, sqlite3
//! takes it as text.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Definition = @import("create_table.zig").Definition;
const Entry = @import("schema.zig").Entry;
const max_depth = @import("sql_expression.zig").max_depth;
const Name = @import("sql_expression.zig").Name;
const parseDefinition = @import("create_table.zig").parse;
const readNumber = @import("sql_token.zig").readNumber;
const Affinity = @import("create_table.zig").Affinity;
const Reader = @import("sql_select.zig").Reader;
const Select = @import("sql_select.zig").Select;
const subquery = @import("subquery.zig");
const Subquery = subquery.Subquery;
const Tree = @import("sql_expression.zig").Tree;
const Written = @import("sql_expression.zig").Expression;
const testing = std.testing;
const eqlName = std.ascii.eqlIgnoreCase;

/// The most columns of the result, once each `*` is replaced by the columns of the tables, and the most terms of an `ORDER BY`
/// or a `GROUP BY`. This is the default limit of sqlite3.
pub const max_columns = 2000;

/// The most parts of all expressions of a statement together, if each use of a name or number of a column of the result
/// counts as all parts of that column. A constant, a name, and an operator are one part each.
///
/// A name that stands for the columns of several tables counts as one part more for each of them.
///
/// A name for a column of a `SELECT` in the `FROM` can count as all parts of that column too. Besides, each such `SELECT` counts as `subquery.parts_of_each`, and each of its columns as `subquery.parts_of_column`.
///
/// If `SELECT`s are combined, the parts of all of them count together, and those of the `ORDER BY` once for each `SELECT` that it is looked up in.
///
/// Without such names and numbers, a `SELECT` has no more parts than bytes, so one that is not longer than `query.max_len` never
/// has too many. With them, a short text could stand for more than fits in memory. sqlite3 has no such limit.
pub const max_parts = 1_000_000;

/// The most tables of a statement. sqlite3 has the same limit.
pub const max_tables = 64;

/// With more tables than this, sqlite3 refuses the statement before it looks up any names.
const max_read_tables = 200;

/// The reasons to refuse a statement.
pub const Error = Allocator.Error || error{
    /// The result, the `ORDER BY`, or the `GROUP BY` has more than `max_columns`.
    TooManyColumns,
    /// The expressions have more than `max_parts`.
    StatementTooLarge,
    /// There is no table with the name after `FROM`, or the table of a `t.*` is another one. The
    /// tables that sqlite3 has without a `CREATE`, such as `pragma_table_list`, count as unknown.
    UnknownTable,
    /// There is a `*`, but no `FROM`.
    MissingTable,
    /// The table has no index with the name after `INDEXED BY`.
    UnknownIndex,
    /// Nothing that can be used at that place has the name.
    UnknownColumn,
    /// More than one table has a column with the name, or a rowid if it is a name of that.
    AmbiguousColumn,
    /// A name after `USING` is not that of a column on both sides of the join.
    UnknownJoinColumn,
    /// The `ON` of a `LEFT`, `RIGHT`, or `FULL JOIN` uses a table that comes after it. If there is a `RIGHT` or `FULL JOIN`
    /// anywhere in the statement, no other `ON` can do so either.
    TableNotJoinedYet,
    /// There are more than `max_tables`.
    TooManyTables,
    /// The name or number of a column of the result that has an aggregate function in it, where there
    /// can be none: in `WHERE`, in `GROUP BY`, or in another aggregate function.
    MisusedAlias,
    /// An aggregate function where there can be none, as in another aggregate function.
    MisusedAggregate,
    /// A `HAVING`, but neither a `GROUP BY` nor an aggregate function in the result.
    MisusedHaving,
    /// A number in `ORDER BY` or `GROUP BY` that is not one of a column of the result.
    OutOfRange,
    /// The `SELECT`s that are combined do not all have the same number of columns.
    ColumnCountMismatch,
    /// A term of the `ORDER BY` of combined `SELECT`s is not a column of any of them.
    UnmatchedOrderTerm,
    /// There is a join in parentheses, `SELECT`s are combined but not looked up one by one with a `Combination`, there is a `SELECT` in the `FROM` that is not in `Scope.subqueries`, or a table is `sqlite_schema`, a view, a virtual table, or one whose statement cannot be read.
    Unsupported,
};

/// What a name stands for.
pub const Reference = union(enum) {
    /// It is never the alias of the rowid.
    column: Column,
    /// The rowid of the table with this index in `Query.tables`. Also the column that is an alias of it.
    rowid: usize,
    /// The columns of several tables that a `FULL JOIN` makes one of. The value is that of the first one that is not NULL, but
    /// the affinity and the collation are those of the first one. There are at least two, and each is a `column` or a `rowid`.
    merged: []const Reference,
    /// A column of a `SELECT` in the `FROM` whose tables took its place. It counts as a column with the affinity and the collation of that one. If it is only the name of a column of a table,
    /// the name stands for that and not for this.
    derived: *const Derived,
    /// The word `true` or `false`. It is the number 1 or 0, but right after an `IS` or `IS NOT`, or
    /// with only a `COLLATE` around it there, it asks whether the left side is true or false.
    boolean: bool,
    /// The name of a column of the result inside an expression. It counts as the expression of that column,
    /// but a `COLLATE` in there does not count for the operators around the name.
    alias: *const Expression,

    /// A column of a table.
    pub const Column = struct {
        /// The index in `Query.tables`.
        table: usize = 0,
        /// The index in `Definition.columns`.
        index: usize,
    };

    /// A column that is computed from those of other tables.
    pub const Derived = struct {
        expression: *const Expression,
        /// null if it has none, as an expression.
        affinity: ?Affinity,
        collation: []const u8,
        /// If the `SELECT` is on the right side of a `LEFT JOIN`, something of its only table that is NULL only in the row of NULLs. Then the column is NULL too. It is a `column` or a `rowid`.
        presence: ?Presence,
        /// How many parts `expression` has, as `max_parts` counts them.
        part_count: usize,

        /// What tells whether there is a row.
        pub const Presence = struct {
            reference: Reference,
            /// The index of its table in `Query.tables`.
            table: usize,
        };
    };

    /// Writes a column as `c` and its index, whatever its name is, and an alias as what it stands for. Before a column of any table
    /// but the first comes a `t` and the index of the table.
    pub fn format(self: Reference, out: *Io.Writer) Io.Writer.Error!void {
        switch (self) {
            .column => |column| {
                if (column.table > 0) try out.print("t{d}.", .{column.table});
                try out.print("c{d}", .{column.index});
            },
            .rowid => |table| {
                if (table > 0) try out.print("t{d}.", .{table});
                try out.writeAll("rowid");
            },
            .merged => |references| {
                for (references, 0..) |reference, i| {
                    try out.writeAll(if (i == 0) "coalesce(" else ", ");
                    try reference.format(out);
                }
                try out.writeByte(')');
            },
            .boolean => |value| try out.writeAll(if (value) "TRUE" else "FALSE"),
            .derived => |derived| try derived.expression.format(out),
            .alias => |expression| try expression.format(out),
        }
    }

    /// Neither is an alias.
    fn eql(a: *const Reference, b: *const Reference) bool {
        if (a.* != .merged or b.* != .merged) return std.meta.eql(a.*, b.*);
        if (a.merged.len != b.merged.len) return false;
        for (a.merged, b.merged) |x, y| if (!std.meta.eql(x, y)) return false;
        return true;
    }
};

/// An expression without unknown names. An alias leads to what it stands for, so a tree can be up to
/// twice as deep as `sql_expression.max_depth`, and trees share their parts.
pub const Expression = Tree(Reference);

/// What the expression stands for if it is an alias, or else the expression itself.
pub fn withoutAlias(expression: *const Expression) *const Expression {
    var inner = expression;
    while (inner.* == .name and inner.name == .alias) inner = inner.name.alias;
    return inner;
}

/// The expression without any `COLLATE` around it, looking through aliases too.
pub fn withoutCollate(expression: *const Expression) *const Expression {
    var inner = withoutAlias(expression);
    while (inner.* == .collate) inner = withoutAlias(inner.collate.operand);
    return inner;
}

/// Whether sqlite3 takes the two expressions for the same one. They have to be written in the same way, but a name can be
/// an alias of what the other one has there. The case of ASCII letters in the names of functions and collations does not
/// matter, and neither does how a small whole number is written. In sqlite3, the case of the digits of a blob does, and nobody knows it here.
pub fn isSame(first: *const Expression, second: *const Expression) bool {
    const a = withoutAlias(first);
    const b = withoutAlias(second);
    if (NullTest.of(a)) |x| {
        const y = NullTest.of(b) orelse return false;
        return x.operator == y.operator and isSame(x.operand, y.operand);
    }
    if (a.* == .match and b.* == .call) return isSameAsCall(&a.match, &b.call);
    if (a.* == .call and b.* == .match) return isSameAsCall(&b.match, &a.call);
    if (std.meta.activeTag(a.*) != std.meta.activeTag(b.*)) return false;
    // A tree can be deep and this calls itself, so it must not need much of the stack. Nothing is copied out of the trees, and what
    // has many parts has a function of its own.
    switch (a.*) {
        .null => return true,
        .number => |*digits| return areSameNumbers(digits.*, b.number),
        .text => |*text| return std.mem.eql(u8, text.*, b.text),
        .blob => |*bytes| return std.mem.eql(u8, bytes.*, b.blob),
        .name => |*reference| return reference.eql(&b.name),
        .variable => |*number| return number.* == b.variable,
        .unary => |*unary| return unary.operator == b.unary.operator and isSame(unary.operand, b.unary.operand),
        .binary => |*binary| return areSameBinaries(binary, &b.binary),
        .match => |*match| return areSameMatches(match, &b.match),
        .between => |*between| return areSameBetweens(between, &b.between),
        .in => |*in| return isSame(in.value, b.in.value) and areSame(in.items, b.in.items),
        .case => |*case| return areSameCases(case, &b.case),
        .collate => |*collate| return eqlName(collate.collation, b.collate.collation) and isSame(collate.operand, b.collate.operand),
        .cast => |*cast| return std.mem.eql(u8, cast.type_name, b.cast.type_name) and isSame(cast.operand, b.cast.operand),
        .call => |*call| return areSameCalls(call, &b.call),
    }
}

/// `operand ISNULL` or `operand NOTNULL`. sqlite3 takes `operand IS NULL` and `operand IS NOT NULL` for these.
const NullTest = struct {
    operator: enum { is_null, not_null },
    operand: *const Expression,

    fn of(expression: *const Expression) ?NullTest {
        switch (expression.*) {
            .unary => |*unary| return switch (unary.operator) {
                .is_null => .{ .operator = .is_null, .operand = unary.operand },
                .not_null => .{ .operator = .not_null, .operand = unary.operand },
                else => null,
            },
            .binary => |*binary| return if (binary.right.* != .null) null else switch (binary.operator) {
                .is => .{ .operator = .is_null, .operand = binary.left },
                .is_not => .{ .operator = .not_null, .operand = binary.left },
                else => null,
            },
            else => return null,
        }
    }
};

/// Whether the expression is only the word `false` or a number that is written as 0. sqlite3 treats these unlike others
/// that are never true, such as `0.0`.
pub fn isWrittenFalse(expression: *const Expression) bool {
    const inner = withoutAlias(expression);
    return switch (inner.*) {
        .number => |digits| isWrittenZero(digits),
        .name => |reference| reference == .boolean and !reference.boolean,
        else => false,
    };
}

/// With a `_` in the number, sqlite3 does not see that it is 0.
fn isWrittenZero(digits: []const u8) bool {
    const is_hex = digits.len > 2 and std.ascii.toLower(digits[1]) == 'x';
    return std.mem.allEqual(u8, if (is_hex) digits[2..] else digits, '0');
}

/// A `_` in a number changes nothing.
fn areSameNumbers(a: []const u8, b: []const u8) bool {
    if (smallInteger(a)) |integer| return integer == smallInteger(b);
    var others = std.mem.splitScalar(u8, b, '_');
    var rest: []const u8 = others.first();
    for (a) |byte| {
        if (byte == '_') continue;
        while (rest.len == 0) rest = others.next() orelse return false;
        if (rest[0] != byte) return false;
        rest = rest[1..];
    }
    return rest.len == 0 and others.next() == null;
}

/// The value of a whole number, if it fits in 32 bits with a sign.
fn smallInteger(digits: []const u8) ?i32 {
    const is_hex = digits.len > 2 and std.ascii.toLower(digits[1]) == 'x';
    return std.fmt.parseInt(i32, if (is_hex) digits[2..] else digits, if (is_hex) 16 else 10) catch null;
}

/// sqlite3 takes `value LIKE pattern` for `like(pattern, value)`.
fn isSameAsCall(match: *const Expression.Match, call: *const Expression.Call) bool {
    if (!eqlName(call.name.text, @tagName(match.operator)) or call.is_distinct) return false;
    if (call.arguments.len != @as(usize, if (match.escape == null) 2 else 3)) return false;
    if (match.escape) |escape| if (!isSame(escape, &call.arguments[2])) return false;
    return isSame(match.pattern, &call.arguments[0]) and isSame(match.value, &call.arguments[1]);
}

fn areSameBinaries(a: *const Expression.Binary, b: *const Expression.Binary) bool {
    return a.operator == b.operator and isSame(a.left, b.left) and isSame(a.right, b.right);
}

fn areSameMatches(a: *const Expression.Match, b: *const Expression.Match) bool {
    return a.operator == b.operator and isSame(a.pattern, b.pattern) and isSame(a.value, b.value) and areSameOrNull(a.escape, b.escape);
}

fn areSameBetweens(a: *const Expression.Between, b: *const Expression.Between) bool {
    return isSame(a.value, b.value) and isSame(a.lower, b.lower) and isSame(a.upper, b.upper);
}

fn areSameCases(a: *const Expression.Case, b: *const Expression.Case) bool {
    if (a.branches.len != b.branches.len or !areSameOrNull(a.operand, b.operand)) return false;
    for (a.branches, b.branches) |*x, *y| if (!isSame(&x.when, &y.when) or !isSame(&x.then, &y.then)) return false;
    return areSameOrNull(a.otherwise, b.otherwise);
}

/// sqlite3 forgets whether there was a `*` or no argument.
pub fn areSameCalls(a: *const Expression.Call, b: *const Expression.Call) bool {
    return eqlName(a.name.text, b.name.text) and a.is_distinct == b.is_distinct and areSame(a.arguments, b.arguments);
}

fn areSameOrNull(a: ?*const Expression, b: ?*const Expression) bool {
    return isSame(a orelse return b == null, b orelse return false);
}

fn areSame(a: []const Expression, b: []const Expression) bool {
    if (a.len != b.len) return false;
    for (a, b) |*x, *y| if (!isSame(x, y)) return false;
    return true;
}

/// A `SELECT` statement whose names are all known.
pub const Query = struct {
    is_distinct: bool,
    /// There is at least one. Each `*` is replaced by the columns of the tables.
    columns: []const Column,
    /// Joined from left to right. Empty if there is no `FROM`.
    tables: []const Table,
    /// For each table in the order in which they are written, its index in `tables`. That is another one only if `resolveInOrder` was asked for it.
    written_places: []const usize,
    where: ?Expression,
    /// Conditions that are written in an `ON`, but count as part of the `WHERE`, even with a `LEFT JOIN`. As in sqlite3, these are the
    /// ones between the outer `AND`s that are only the name of a column of the result, with or without a `COLLATE`.
    moved: []const *const Expression,
    /// The `WHERE`s of the `SELECT`s whose tables are among `tables`, the innermost first. As in sqlite3, they come before `where`. Those on the right side of a `LEFT JOIN` are in `Table.inner_where`.
    inner_wheres: []const *const Expression,
    /// Every `ON` as it is written, in the order of the tables. If there is no `LEFT`, `RIGHT`, or `FULL JOIN`, sqlite3 takes the
    /// `WHERE` and then these for one long condition with `AND`s in between.
    ons: []const *const Expression,
    /// Empty if there is no `GROUP BY`. A number of a column is replaced by its expression. A number
    /// that is still here is only a constant.
    group_by: []const Expression,
    /// For each of `group_by`, the index of the column of the result that sqlite3 takes for the same. That is the one with the
    /// number that is written, or the last one with the same expression. null if there is none.
    group_columns: []const ?usize,
    /// There is one only if there is a `GROUP BY` or an aggregate function in the result.
    having: ?Expression,
    /// Empty if there is no `ORDER BY`. For numbers, the same as for `group_by`.
    order_by: []const OrderTerm,
    limit: ?Limit,
    /// How many parts all expressions have, as `max_parts` counts them, with those of the `SELECT`s before this one.
    part_count: usize,

    /// One column of the result.
    pub const Column = struct {
        expression: Expression,
        /// The name after `AS`, or that of the column if it comes from a `*`. null if there is neither.
        name: ?[]const u8,
        /// The one that a `SELECT` around this one sees, before equal ones are told apart. `subquery.nameOf` tells what it is.
        outer_name: []const u8,
        /// Whether there is an aggregate function in `expression`.
        has_aggregate: bool,
        /// How many parts `expression` has, as `max_parts` counts them.
        part_count: usize,
        /// The last place where a table that `expression` uses is written, counting from 0. 0 if it uses none.
        last_table: usize,
    };

    /// A table that rows come from, and how it is joined with all tables before it.
    pub const Table = struct {
        entry: *const Entry,
        definition: *const Definition,
        /// What gives the rows, if it is a `SELECT` in the `FROM`. Then `entry` and `definition` belong to that, and nothing of them is in the file.
        subquery: ?*Subquery = null,
        index: Select.IndexChoice,
        /// This is `.inner` for the first one.
        join: Select.Join,
        condition: Condition,
        /// The `ON`, as it is written.
        on: ?*const Expression = null,
        /// If this is the only table of a `SELECT` on the right side of a `LEFT JOIN`, the conditions of that. They belong to the join, and come before its own.
        inner_where: []const *const Expression = &.{},

        /// Which rows of the two sides belong together.
        pub const Condition = union(enum) {
            /// All of them.
            none,
            /// Those for which all of these are true. They are what is between the outer `AND`s of the `ON`, without those in
            /// `Query.moved`. Where no `LEFT`, `RIGHT`, or `FULL JOIN` is in the way, they can use tables that come later, and then
            /// they count as part of the `WHERE`. Without any such join, `Query.ons` is simpler to use.
            on: []const *const Expression,
            /// Those for which all of these are equal, from a `USING` or a `NATURAL JOIN`.
            equal: []const Pair,
        };

        /// Two columns with the same name.
        pub const Pair = struct {
            /// From the tables before this one.
            left: Reference,
            /// From this one.
            right: Reference,
        };
    };

    /// One term of `ORDER BY`.
    pub const OrderTerm = struct {
        expression: Expression,
        /// The index of the column of this query's own result whose name or number is written. null if it is another expression, or if the term comes from a `SELECT` in the `FROM` that is inlined.
        column: ?usize,
        is_descending: bool,
        /// Where NULL goes.
        nulls: @FieldType(Select.OrderTerm, "nulls"),
    };

    /// How many rows to return. There are no columns in these.
    pub const Limit = struct {
        count: Expression,
        /// null if it is not given.
        offset: ?Expression,
    };
};

/// What the `SELECT`s of a combined statement have in common while their names are looked up. Call `resolve` for each of them, from left to right, and then `finish`.
pub const Combination = struct {
    /// That of the whole statement.
    order_by: []const Select.OrderTerm,
    /// For each term of `order_by`, the index of the column of the result that it stands for. null if it is none of any `SELECT` so far.
    columns: []?usize,
    /// How many columns each `SELECT` has. null before the first one.
    column_count: ?usize = null,
    /// How many parts all of them have, as `max_parts` counts them.
    part_count: usize = 0,

    /// Like `resolveInOrder` for one `SELECT` alone, in the written order. As in sqlite3, a term of the `ORDER BY` is a column of the first `SELECT` that has one with its name, or else one that is written like it.
    pub fn resolve(self: *Combination, arena: Allocator, select: *const Select, scope: Scope) Error!Query {
        return resolveSelect(arena, select, scope, null, self);
    }

    /// Checks that every term of the `ORDER BY` was found.
    pub fn finish(self: *const Combination) error{UnmatchedOrderTerm}!void {
        for (self.columns) |column| if (column == null) return error.UnmatchedOrderTerm;
    }

    /// `resolver` knows the columns of the result.
    fn findTerms(self: *Combination, resolver: *Resolver) Error!void {
        const count = resolver.columns.len;
        if (count != self.column_count orelse count) return error.ColumnCountMismatch;
        self.column_count = count;
        for (self.columns, self.order_by) |*column, *written| {
            if (column.* == null) column.* = try resolver.resultColumn(&written.expression);
        }
    }
};

/// What the names of tables are looked up in.
pub const Scope = struct {
    /// All rows of `sqlite_schema`.
    entries: []const Entry,
    /// Every `SELECT` in a `FROM` of the statement.
    subqueries: *const subquery.Set = &.none,
    /// Whether the `SELECT` is one of several that are combined. Then it takes over no `ORDER BY` and no `LIMIT` from one in its `FROM`, as in sqlite3. A condition from outside could not be computed in it otherwise.
    is_combined: bool = false,

    /// Returns null if the item of the `FROM` is not a `SELECT`.
    fn subqueryOf(self: Scope, source: *const Select.Source) error{Unsupported}!?*Subquery {
        return if (source.object != .select) null else self.subqueries.find(source.object.select) orelse error.Unsupported;
    }
};

/// Finds what the names in `select` stand for. `entries` are all rows of `sqlite_schema`. The result is
/// owned by `arena` and also points into `select` and `entries`.
pub fn resolve(arena: Allocator, select: *const Select, entries: []const Entry) Error!Query {
    return resolveInOrder(arena, select, .{ .entries = entries }, null);
}

/// Like `resolve`, but `Query.tables` are in another order than the written one. `order` has the place where each of them is written, counting from 0. All of them have to be
/// joined with `.inner`. Everything else is as it is written: the names mean the same, also the one of a `USING`, and so do the order of the columns of a `*` and the two sides of each condition.
/// The tables of a `SELECT` that is inlined count as written in its place.
pub fn resolveInOrder(arena: Allocator, select: *const Select, scope: Scope, order: ?[]const usize) Error!Query {
    return resolveSelect(arena, select, scope, order, null);
}

/// Finds what the names in a `LIMIT` stand for, which cannot be a column.
pub fn resolveLimit(arena: Allocator, limit: *const Select.Limit) Error!Query.Limit {
    var without_names: Resolver = .{ .arena = arena, .allows_calls = false };
    return .{
        .count = try without_names.expression(&limit.count),
        .offset = if (limit.offset) |*offset| try without_names.expression(offset) else null,
    };
}

/// `combination` is given if `select` is one of several that are combined.
fn resolveSelect(arena: Allocator, select: *const Select, scope: Scope, order: ?[]const usize, combination: ?*Combination) Error!Query {
    const places = if (order) |given| places: {
        const places = try arena.alloc(usize, given.len);
        for (given, 0..) |written, place| places[written] = place;
        break :places places;
    } else null;
    var joined: Joined = .{ .arena = arena, .scope = scope, .places = places };
    var query = try joined.resolve(select, combination, combination != null or scope.is_combined, if (combination) |all| all.part_count else 0);
    if (combination) |all| all.part_count = query.part_count;
    const tables = joined.tables.items;
    if (tables.len > max_tables) return error.TooManyTables;
    const placed = try arena.alloc(Query.Table, tables.len);
    const written_places = try arena.alloc(usize, tables.len);
    var ons: std.ArrayList(*const Expression) = .empty;
    for (tables, written_places, 0..) |table, *place, number| {
        place.* = joined.placeOf(number);
        placed[place.*] = table;
        if (table.on) |condition| try ons.append(arena, condition);
    }
    query.tables = placed;
    query.written_places = written_places;
    query.ons = ons.items;
    query.moved = joined.moved.items;
    query.inner_wheres = joined.wheres.items;
    return query;
}

/// Whether the tables of `subquery`, which is the item with the index `index` in the `FROM` of `select`, take its place. Otherwise it is a table of its own. The rows are the same, but with this, an index
/// can find them, and an expression is computed only where its value is needed. sqlite3 does this in most of these cases too, so it shows if a value cannot be computed.
fn isInlined(select: *const Select, index: usize, inner: *const Subquery, is_combined: bool) bool {
    if (!inner.is_simple or inner.inlined_depth >= subquery.max_inlined_depth or inner.largest_column > subquery.max_inlined_parts) return false;
    for (select.from) |*source| switch (source.join) {
        .right, .full => return false,
        .inner, .cross, .left => {},
    };
    if (select.from[index].join == .left and !inner.has_presence) return false;
    const has_order = inner.has_order and !inner.losesOrderIn(select);
    if (!has_order and inner.limit == .none) return true;
    // These become those of the whole `SELECT`, so it can have nothing that comes before them.
    if (is_combined or select.from.len > 1 or select.is_distinct or subquery.isGrouped(select)) return false;
    // The `ORDER BY` of this one takes the place of the other. That is right only if the other does not decide which rows the `LIMIT` lets through. If it does not, any of them will do.
    if (select.order_by.len > 0 and inner.limit_has_order) return false;
    return switch (inner.limit) {
        .none => true,
        .without_offset => select.where == null and select.limit == null,
        .with_offset => false,
    };
}

/// The tables of a `SELECT`, with those of each one in its `FROM` that is inlined.
const Joined = struct {
    arena: Allocator,
    scope: Scope,
    /// For each of `tables`, its index in `Query.tables`. null if they stay in the written order.
    places: ?[]const usize,
    /// In the written order.
    tables: std.ArrayList(Query.Table) = .empty,
    /// What becomes `Query.inner_wheres`.
    wheres: std.ArrayList(*const Expression) = .empty,
    moved: std.ArrayList(*const Expression) = .empty,

    fn placeOf(self: *const Joined, number: usize) usize {
        return if (self.places) |places| places[number] else number;
    }

    /// Resolves `select` and adds its tables. `is_combined` is as in `Scope`, but only for `select` itself and not for one that is inlined in it. Nothing of `Query` that is about these is set. The parts are counted from `part_count` on. This calls itself for each `SELECT` that is inlined, which
    /// is at most `subquery.max_inlined_depth` deep.
    fn resolve(self: *Joined, select: *const Select, combination: ?*Combination, is_combined: bool, part_count: usize) Error!Query {
        const arena = self.arena;
        if (select.rest.len > 0) return error.Unsupported;
        if (select.from.len > max_read_tables) return error.TooManyTables;
        for (select.from) |*written| if (written.object == .group) return error.Unsupported;
        var resolver: Resolver = .{ .arena = arena, .part_count = part_count };
        // Of several mistakes, the one that is found first is mostly the same as in sqlite3 with this order.
        const sources = try arena.alloc(Source, select.from.len);
        const numbers = try arena.alloc(usize, select.from.len);
        var moved_order: []const Query.OrderTerm = &.{};
        var moved_limit: ?Query.Limit = null;
        for (sources, numbers, select.from, 0..) |*source, *number, *written, index| {
            number.* = self.tables.items.len;
            const place = number.*;
            if (try self.scope.subqueryOf(written)) |inner| if (isInlined(select, index, inner, is_combined)) {
                const inlined = try self.inlineTables(inner, written.join, &resolver);
                source.* = inlined.source;
                source.name = written.alias;
                source.join = written.join;
                moved_order = if (inner.losesOrderIn(select)) &.{} else inlined.order_by;
                moved_limit = inlined.limit;
                continue;
            };
            var table = try self.findSource(written);
            table.join = written.join;
            if (table.subquery) |inner| inner.loses_order = inner.losesOrderIn(select);
            try self.tables.append(arena, table);
            source.* = .{
                .name = written.alias orelse if (written.object == .table) written.object.table.name else null,
                .definition = table.definition,
                .has_rowid = !table.definition.without_rowid,
                .is_subquery = table.subquery != null,
                .place = self.placeOf(place),
                .join = written.join,
                .is_shared = try newFlags(arena, table.definition.columns.len),
            };
        }
        resolver.sources = sources;
        for (numbers, select.from, 0..) |number, *written, i| {
            const condition: Query.Table.Condition = switch (written.condition) {
                // The names in an `ON` are looked up together with those in the `WHERE`.
                .none, .on => .none,
                .natural => .{ .equal = try resolver.naturalPairs(i) },
                .using => |names| .{ .equal = try resolver.usingPairs(i, names) },
            };
            // The first table of a `SELECT` that is inlined has no condition of its own.
            self.tables.items[number].condition = condition;
        }

        const limit: ?Query.Limit = if (select.limit) |*limit| try resolveLimit(arena, limit) else null;

        // A column of the result cannot use the names of the others, so they are not there yet.
        resolver.columns = try resolver.resultColumns(select.columns);

        const is_aggregated = select.group_by.len > 0 or for (resolver.columns) |*column| {
            if (column.has_aggregate) break true;
        } else false;
        if (select.having != null and !is_aggregated) return error.MisusedHaving;
        resolver.allows_aggregate = true;
        const having = if (select.having) |*having| try resolver.expression(having) else null;
        resolver.allows_aggregate = false;
        // sqlite3 refuses one in a `WHERE` right away only if the statement gives a row for each row of the table.
        resolver.allows_calls = is_aggregated;
        const where = if (select.where) |*where| try resolver.expression(where) else null;
        const has_right_join = resolver.lastRightJoin() != null;
        var uses_later_table = false;
        for (numbers, select.from, 0..) |number, *written, i| if (written.condition == .on) {
            resolver.last_table = 0;
            const condition = try resolver.node(&written.condition.on);
            const table = &self.tables.items[number];
            table.on = condition;
            var kept: std.ArrayList(*const Expression) = .empty;
            try splitOn(arena, condition, &kept, &self.moved);
            table.condition = .{ .on = kept.items };
            // sqlite3 does not look at one that is moved as a whole.
            if (condition.* == .name and condition.name == .alias) continue;
            const is_outer = switch (table.join) {
                .inner, .cross => false,
                .left, .right, .full => true,
            };
            uses_later_table = uses_later_table or (resolver.last_table > i and (is_outer or has_right_join));
        };
        resolver.allows_aggregate = true;
        resolver.allows_calls = true;
        if (@max(select.order_by.len, select.group_by.len) > max_columns) return error.TooManyColumns;
        const order_by = try arena.alloc(Query.OrderTerm, select.order_by.len);
        for (order_by, select.order_by) |*term, *written| {
            const resolved = try resolver.term(&written.expression, .order);
            term.* = .{ .expression = resolved.expression, .column = resolved.column, .is_descending = written.is_descending, .nulls = written.nulls };
        }
        if (combination) |all| try all.findTerms(&resolver);
        resolver.allows_aggregate = false;
        resolver.allows_calls = false;
        const group_by = try arena.alloc(Expression, select.group_by.len);
        const group_columns = try arena.alloc(?usize, select.group_by.len);
        for (group_by, group_columns, select.group_by) |*term, *column, *written| {
            const resolved = try resolver.term(written, .group);
            term.* = resolved.expression;
            column.* = resolved.column;
            if (resolved.column == null) for (resolver.columns, 0..) |*other, i| {
                if (isSame(term, &other.expression)) column.* = i;
            };
        }
        // sqlite3 finds these only after all names are known.
        if (uses_later_table) return error.TableNotJoinedYet;
        if (select.from.len > max_tables) return error.TooManyTables;
        return .{
            .is_distinct = select.is_distinct,
            .columns = resolver.columns,
            .tables = &.{},
            .written_places = &.{},
            .where = where,
            .moved = &.{},
            .inner_wheres = &.{},
            .ons = &.{},
            .group_by = group_by,
            .group_columns = group_columns,
            .having = having,
            .order_by = if (order_by.len > 0) order_by else moved_order,
            .limit = limit orelse moved_limit,
            .part_count = resolver.part_count,
        };
    }

    /// What `inlineTables` returns.
    const Inlined = struct {
        /// Its name and its join are not set.
        source: Source,
        order_by: []const Query.OrderTerm,
        limit: ?Query.Limit,
    };

    /// Adds the tables of `inner` in its place, and its conditions.
    fn inlineTables(self: *Joined, inner: *const Subquery, join: Select.Join, outer: *Resolver) Error!Inlined {
        const arena = self.arena;
        const number = self.tables.items.len;
        const where_count = self.wheres.items.len;
        const query = try self.resolve(inner.select, null, false, outer.part_count);
        outer.part_count = query.part_count;
        if (query.where) |where| try self.wheres.append(arena, try outer.keep(where));
        const first = &self.tables.items[number];
        first.join = join;
        var presence: ?Reference.Derived.Presence = null;
        if (join == .left) {
            std.debug.assert(self.tables.items.len == number + 1);
            first.inner_where = try arena.dupe(*const Expression, self.wheres.items[where_count..]);
            self.wheres.shrinkRetainingCapacity(where_count);
            const table = self.placeOf(number);
            // No part of this primary key is ever NULL.
            const reference: Reference = if (first.definition.without_rowid) .{ .column = .{ .table = table, .index = first.definition.primary_key[0] } } else .{ .rowid = table };
            presence = .{ .reference = reference, .table = table };
        }
        const references = try arena.alloc(Reference, query.columns.len);
        for (references, query.columns, inner.definition.columns) |*reference, *column, *described| {
            if (column.expression == .name) switch (column.expression.name) {
                .column, .rowid => {
                    reference.* = column.expression.name;
                    continue;
                },
                .derived => if (presence == null) {
                    reference.* = column.expression.name;
                    continue;
                },
                .merged, .boolean, .alias => {},
            };
            const derived = try arena.create(Reference.Derived);
            derived.* = .{
                .expression = &column.expression,
                .affinity = if (described.has_affinity) described.affinity else null,
                .collation = described.collation,
                .presence = presence,
                .part_count = column.part_count,
            };
            reference.* = .{ .derived = derived };
        }
        return .{
            .source = .{
                .name = undefined,
                .definition = &inner.definition,
                .references = references,
                .has_rowid = false,
                .is_subquery = true,
                .place = undefined,
                .join = undefined,
                .is_shared = try newFlags(arena, references.len),
            },
            .order_by = try handedOver(arena, query.order_by),
            .limit = query.limit,
        };
    }

    /// The `ORDER BY` of a `SELECT` that is inlined, for the one around it. The columns whose names or numbers are written are those of its own result, and the one around it can have others in these places.
    fn handedOver(arena: Allocator, order_by: []const Query.OrderTerm) Allocator.Error![]const Query.OrderTerm {
        const terms = try arena.dupe(Query.OrderTerm, order_by);
        for (terms) |*term| term.column = null;
        return terms;
    }

    fn findSource(self: *const Joined, written: *const Select.Source) Error!Query.Table {
        const inner = try self.scope.subqueryOf(written) orelse return findTable(&written.object.table, self.scope.entries);
        return .{ .entry = &inner.entry, .definition = &inner.definition, .subquery = inner, .index = .any, .join = .inner, .condition = .none };
    }

    fn newFlags(arena: Allocator, count: usize) Allocator.Error![]bool {
        const flags = try arena.alloc(bool, count);
        @memset(flags, false);
        return flags;
    }
};

/// Divides an `ON` into the conditions between its outer `AND`s. Those that count as part of the `WHERE` go into `moved`, and the
/// others into `kept`.
pub fn splitOn(arena: Allocator, condition: *const Expression, kept: *std.ArrayList(*const Expression), moved: *std.ArrayList(*const Expression)) Allocator.Error!void {
    var inner = condition;
    while (inner.* == .collate) inner = inner.collate.operand;
    if (inner.* == .binary and inner.binary.operator == .@"and") {
        try splitOn(arena, inner.binary.left, kept, moved);
        return splitOn(arena, inner.binary.right, kept, moved);
    }
    try (if (inner.* == .name and inner.name == .alias) moved else kept).append(arena, condition);
}

/// Finds the table as if it was the first one, and without its condition.
fn findTable(source: *const Select.Table, entries: []const Entry) Error!Query.Table {
    if (isAnyOf(source.name, &.{ "sqlite_schema", "sqlite_master", "sqlite_temp_schema", "sqlite_temp_master" })) return error.Unsupported;
    if (source.schema) |schema| if (!eqlName(schema, main_schema)) return error.UnknownTable;
    for (entries) |*entry| {
        if (!eqlName(entry.name, source.name)) continue;
        const kind = switch (entry.object) {
            .table => |*kind| kind,
            .view => return error.Unsupported,
            .index, .trigger => continue,
        };
        if (kind.* != .definition) return error.Unsupported;
        switch (source.index) {
            .any, .none => {},
            .only => |index| if (!hasIndex(entries, entry.name, index)) return error.UnknownIndex,
        }
        return .{ .entry = entry, .definition = &kind.definition, .index = source.index, .join = .inner, .condition = .none };
    }
    return error.UnknownTable;
}

fn hasIndex(entries: []const Entry, table_name: []const u8, name: []const u8) bool {
    for (entries) |entry| {
        if (entry.object == .index and eqlName(entry.table_name, table_name) and eqlName(entry.name, name)) return true;
    }
    return false;
}

fn isAnyOf(name: []const u8, others: []const []const u8) bool {
    for (others) |other| if (eqlName(name, other)) return true;
    return false;
}

/// The name of the only database that can be read.
const main_schema = "main";

/// What the names of the columns of a table depend on.
const Source = struct {
    /// What can come before the dot of a column. null for a `SELECT` without a name.
    name: ?[]const u8,
    definition: *const Definition,
    /// What each of the columns stands for, if it is a `SELECT` that is inlined.
    references: ?[]const Reference = null,
    has_rowid: bool,
    /// Whether it is a `SELECT`. Then no name of a database can come before its own.
    is_subquery: bool,
    /// Its index in `Query.tables`. Not set if there are `references`.
    place: usize,
    join: Select.Join,
    /// For each column, whether a `USING` or a `NATURAL JOIN` compares it with one of the tables before this one.
    is_shared: []bool,

    fn columnNamed(self: *const Source, name: []const u8) ?usize {
        for (self.definition.columns, 0..) |column, i| if (eqlName(column.name, name)) return i;
        return null;
    }

    fn isNamed(self: *const Source, name: []const u8) bool {
        return eqlName(name, self.name orelse return false);
    }

    fn isRightJoin(self: *const Source) bool {
        return self.join == .right or self.join == .full;
    }

    /// What a name for the column with this index in `Definition.columns` stands for.
    fn referenceTo(self: *const Source, column: usize) Reference {
        if (self.references) |references| return references[column];
        return if (self.definition.rowid_alias == column) .{ .rowid = self.place } else .{ .column = .{ .table = self.place, .index = column } };
    }
};

const Resolver = struct {
    arena: Allocator,
    /// The tables whose columns can be used, in the order in which they are written. All indexes of tables here are for this, except `Source.place` and those in a `Reference`.
    sources: []const Source = &.{},
    /// The columns of the result, if their names can be used.
    columns: []const Query.Column = &.{},
    /// Whether the name of a column with an aggregate function can be used.
    allows_aggregate: bool = false,
    /// Whether an aggregate function can be written.
    allows_calls: bool = true,
    /// Set when there was an aggregate function.
    has_aggregate: bool = false,
    /// How many parts there are so far, as `max_parts` counts them.
    part_count: usize = 0,
    /// The largest index of a table that was used since this was set to 0.
    last_table: usize = 0,

    fn addParts(self: *Resolver, count: usize) error{StatementTooLarge}!void {
        // Neither is ever much more than `max_parts`, so the sum fits.
        self.part_count += count;
        if (self.part_count > max_parts) return error.StatementTooLarge;
    }

    /// A column of an inlined `SELECT` counts as all of its parts each time.
    fn addPartsOf(self: *Resolver, reference: Reference) error{StatementTooLarge}!void {
        if (reference == .derived) try self.addParts(reference.derived.part_count);
    }

    /// The index of the last table that is joined with `RIGHT` or `FULL`.
    fn lastRightJoin(self: *const Resolver) ?usize {
        var last: ?usize = null;
        for (self.sources, 0..) |*source, i| if (source.isRightJoin()) {
            last = i;
        };
        return last;
    }

    /// The columns of the table with the index `table` whose names are in one of the tables before it.
    fn naturalPairs(self: *Resolver, table: usize) Error![]const Query.Table.Pair {
        const source = &self.sources[table];
        var pairs: std.ArrayList(Query.Table.Pair) = .empty;
        for (source.definition.columns, 0..) |*column, i| {
            const left = try self.leftReference(table, column.name) orelse continue;
            source.is_shared[i] = true;
            try self.addPartsOf(source.referenceTo(i));
            try pairs.append(self.arena, .{ .left = left, .right = source.referenceTo(i) });
        }
        return pairs.items;
    }

    /// The columns with these names in the table with the index `table`, and in those before it.
    fn usingPairs(self: *Resolver, table: usize, names: []const []const u8) Error![]const Query.Table.Pair {
        const source = &self.sources[table];
        const pairs = try self.arena.alloc(Query.Table.Pair, names.len);
        for (pairs, names) |*pair, name| {
            const index = source.columnNamed(name) orelse return error.UnknownJoinColumn;
            const left = try self.leftReference(table, name) orelse return error.UnknownJoinColumn;
            source.is_shared[index] = true;
            try self.addPartsOf(source.referenceTo(index));
            pair.* = .{ .left = left, .right = source.referenceTo(index) };
        }
        return pairs;
    }

    /// What the table with the index `end` is compared with for the column `name`. null if no table before it has the column.
    ///
    /// This is the first one, even if others have the column too. Only with a `RIGHT` or `FULL JOIN` anywhere in the statement, it is
    /// all of them, and then the others have to be shared already.
    fn leftReference(self: *Resolver, end: usize, name: []const u8) Error!?Reference {
        const has_right_join = self.lastRightJoin() != null;
        var first: ?Reference = null;
        var merged: std.ArrayList(Reference) = .empty;
        for (self.sources[0..end]) |*source| {
            const index = source.columnNamed(name) orelse continue;
            const reference = source.referenceTo(index);
            try self.addPartsOf(reference);
            if (first) |before| {
                if (!source.is_shared[index]) return error.AmbiguousColumn;
                if (merged.items.len == 0) try merged.append(self.arena, before);
                try merged.append(self.arena, reference);
            } else {
                if (!has_right_join) return reference;
                first = reference;
            }
        }
        if (merged.items.len == 0) return first;
        try self.addParts(merged.items.len);
        return .{ .merged = merged.items };
    }

    fn resultColumns(self: *Resolver, written: []const Select.Column) Error![]const Query.Column {
        var columns: std.ArrayList(Query.Column) = .empty;
        for (written) |*column| switch (column.*) {
            .value => |*value| {
                if (columns.items.len == max_columns) return error.TooManyColumns;
                self.has_aggregate = false;
                self.last_table = 0;
                const parts_before = self.part_count;
                const resolved = try self.expression(&value.expression);
                try columns.append(self.arena, .{
                    .expression = resolved,
                    .name = value.alias,
                    .outer_name = subquery.nameOf(value),
                    .has_aggregate = self.has_aggregate,
                    .part_count = self.part_count - parts_before,
                    .last_table = self.last_table,
                });
            },
            .all => {
                if (self.sources.len == 0) return error.MissingTable;
                for (0..self.sources.len) |table| try self.addColumnsOf(table, false, &columns);
            },
            .all_of => |name| {
                var is_known = false;
                for (self.sources, 0..) |*source, table| {
                    if (!source.isNamed(name)) continue;
                    is_known = true;
                    try self.addColumnsOf(table, true, &columns);
                }
                if (!is_known) return error.UnknownTable;
            },
        };
        return columns.toOwnedSlice(self.arena);
    }

    /// Adds the columns that a `*` stands for in the table with this index, or a `t.*` if `is_named`.
    fn addColumnsOf(self: *Resolver, table: usize, is_named: bool, columns: *std.ArrayList(Query.Column)) Error!void {
        const source = &self.sources[table];
        for (source.definition.columns, 0..) |*column, i| {
            // The first table with the column gives it for all of them.
            if (!is_named and source.is_shared[i]) continue;
            if (columns.items.len == max_columns) return error.TooManyColumns;
            self.last_table = table;
            const parts_before = self.part_count;
            const is_alone = !is_named and self.isMergedLater(table, column.name);
            // A `SELECT` without a name cannot be taken for another one.
            const reference = if (self.sources.len == 1 or (source.name == null and !is_alone)) reference: {
                try self.addPartsOf(source.referenceTo(i));
                break :reference source.referenceTo(i);
            } else (try self.tableReference(.{
                // As in sqlite3, two tables with the same name are refused, and not told apart by their places.
                .table = if (is_alone) null else .{ .text = source.name.? },
                .column = .{ .text = column.name },
            })).?;
            try columns.append(self.arena, .{
                .expression = .{ .name = reference },
                .name = column.name,
                .outer_name = column.name,
                .has_aggregate = false,
                .part_count = 1 + self.part_count - parts_before,
                .last_table = self.last_table,
            });
        }
    }

    /// Whether a `*` has the value of all tables that share the column `name`, and not only that of the table with this index. That
    /// is so on the left of a `RIGHT` or `FULL JOIN`, where all columns of the table can be NULL.
    fn isMergedLater(self: *const Resolver, table: usize, name: []const u8) bool {
        if (table >= self.lastRightJoin() orelse return false) return false;
        for (self.sources[table + 1 ..]) |*later| {
            if (later.is_shared[later.columnNamed(name) orelse continue]) return true;
        }
        return false;
    }

    const Term = struct {
        expression: Expression,
        /// The index of the column of the result that the name or number stands for. null if it is an expression.
        column: ?usize,
    };

    /// Resolves a term of `ORDER BY` or `GROUP BY`. It can be the number of a column of the result. In
    /// `ORDER BY` only, a name alone is first looked for in the result, and then in the tables.
    fn term(self: *Resolver, written: *const Written, clause: enum { order, group }) Error!Term {
        // Of several collations, the outer one counts.
        const collation = if (written.* == .collate) written.collate.collation else null;
        var inner = written;
        while (inner.* == .collate) inner = inner.collate.operand;

        const column: usize = found: {
            if (clause == .order and inner.* == .name) {
                if (self.resultNamed(inner.name)) |column| break :found column;
            }
            const number = try wholeNumber(self.arena, inner) orelse return .{ .expression = try self.expression(written), .column = null };
            if (number < 1 or number > self.columns.len) return error.OutOfRange;
            break :found @intCast(number - 1);
        };
        const value = try self.valueOf(&self.columns[column]);
        return .{ .expression = if (collation) |name| .{ .collate = .{ .operand = value, .collation = name } } else value.*, .column = column };
    }

    /// The index of the column of the result that a term of the `ORDER BY` of combined `SELECT`s stands for. null if there is none in this `SELECT`. A `COLLATE` around the term or the
    /// column does not count.
    fn resultColumn(self: *Resolver, written: *const Written) Error!?usize {
        var inner = written;
        while (inner.* == .collate) inner = inner.collate.operand;
        if (try wholeNumber(self.arena, inner)) |number| {
            if (number < 1 or number > self.columns.len) return error.OutOfRange;
            return @intCast(number - 1);
        }
        if (inner.* == .name) if (self.resultNamed(inner.name)) |column| return column;
        const resolved = self.expression(inner) catch |err| switch (err) {
            // It can still be a column of another `SELECT`.
            error.UnknownColumn, error.AmbiguousColumn, error.MisusedAlias, error.MisusedAggregate => return null,
            else => |e| return e,
        };
        for (self.columns, 0..) |*column, i| if (isSame(withoutCollate(&column.expression), &resolved)) return i;
        return null;
    }

    /// The index of the first column of the result with this name.
    fn resultNamed(self: *const Resolver, name: Name) ?usize {
        if (name.table != null) return null;
        for (self.columns, 0..) |*column, i| if (eqlName(column.name orelse continue, name.column.text)) return i;
        return null;
    }

    /// The expression that a name or number of a column of the result stands for. It counts for `max_parts` each time.
    fn valueOf(self: *Resolver, column: *const Query.Column) error{ MisusedAlias, StatementTooLarge }!*const Expression {
        if (column.has_aggregate and !self.allows_aggregate) return error.MisusedAlias;
        try self.addParts(column.part_count);
        self.last_table = @max(self.last_table, column.last_table);
        return &column.expression;
    }

    /// Resolves a name inside an expression. Those of the tables come first.
    fn nameValue(self: *Resolver, name: Name) Error!Expression {
        if (try self.tableReference(name)) |reference| return .{ .name = reference };
        if (self.resultNamed(name)) |column| return .{ .name = .{ .alias = try self.valueOf(&self.columns[column]) } };
        if (name.table == null and name.column.quote == .none) {
            for ([_]bool{ true, false }) |value| {
                if (eqlName(name.column.text, if (value) "true" else "false")) return .{ .name = .{ .boolean = value } };
            }
        }
        return error.UnknownColumn;
    }

    /// What the name stands for in the tables. null if none of them has it.
    fn tableReference(self: *Resolver, name: Name) error{ OutOfMemory, StatementTooLarge, AmbiguousColumn }!?Reference {
        if (name.schema) |part| if (!eqlName(part.text, main_schema)) return null;
        var found: ?Reference = null;
        // Those that are one column with `found`, and `found` itself. Empty if it is alone.
        var merged: std.ArrayList(Reference) = .empty;
        var is_ambiguous = false;
        var last_table: usize = 0;
        var rowid_table: usize = 0;
        var rowid_count: usize = 0;
        for (self.sources, 0..) |*source, table| {
            if (name.table) |part| if (!source.isNamed(part.text)) continue;
            if (name.schema != null and source.is_subquery) continue;
            const index = source.columnNamed(name.column.text) orelse {
                if (!source.has_rowid) continue;
                rowid_table = table;
                rowid_count += 1;
                continue;
            };
            const reference = source.referenceTo(index);
            if (found) |before| {
                if (!source.is_shared[index]) {
                    // A `RIGHT JOIN` after this can still decide which one it is.
                    is_ambiguous = true;
                    continue;
                }
                switch (source.join) {
                    // The value is never needed, because the one before is the same.
                    .inner, .cross, .left => continue,
                    .right => {
                        merged.clearRetainingCapacity();
                        is_ambiguous = false;
                    },
                    .full => {
                        if (merged.items.len == 0) try merged.append(self.arena, before);
                        try merged.append(self.arena, reference);
                        last_table = table;
                        continue;
                    },
                }
            }
            found = reference;
            last_table = table;
        }
        if (found == null) {
            // A column with one of these names hides only that name.
            if (rowid_count == 0 or !isAnyOf(name.column.text, &.{ "rowid", "oid", "_rowid_" })) return null;
            found = .{ .rowid = self.sources[rowid_table].place };
            last_table = rowid_table;
            is_ambiguous = rowid_count > 1;
        }
        if (is_ambiguous) return error.AmbiguousColumn;
        self.last_table = @max(self.last_table, last_table);
        if (merged.items.len == 0) {
            try self.addPartsOf(found.?);
            return found;
        }
        try self.addParts(merged.items.len);
        for (merged.items) |reference| try self.addPartsOf(reference);
        return .{ .merged = merged.items };
    }

    fn expression(self: *Resolver, written: *const Written) Error!Expression {
        try self.addParts(1);
        switch (written.*) {
            .null => return .null,
            .number => |digits| return .{ .number = digits },
            .text => |text| return .{ .text = text },
            .blob => |bytes| return .{ .blob = bytes },
            .name => |name| return self.nameValue(name),
            .variable => |number| return .{ .variable = number },
            .unary => |unary| return .{ .unary = .{ .operator = unary.operator, .operand = try self.node(unary.operand) } },
            .binary => |binary| {
                if (binary.operator == .@"and" and Outline.of(written).is_zero) return dropped;
                return .{ .binary = .{
                    .operator = binary.operator,
                    .left = try self.node(binary.left),
                    .right = try self.node(binary.right),
                } };
            },
            .match => |match| return .{ .match = .{
                .operator = match.operator,
                .value = try self.node(match.value),
                .pattern = try self.node(match.pattern),
                .escape = if (match.escape) |escape| try self.node(escape) else null,
            } },
            .between => |between| return .{ .between = .{
                .value = try self.node(between.value),
                .lower = try self.node(between.lower),
                .upper = try self.node(between.upper),
            } },
            .in => |in| {
                if (in.items.len == 0 and Outline.of(written).is_zero) return dropped;
                return .{ .in = .{ .value = try self.node(in.value), .items = try self.list(in.items) } };
            },
            .case => |case| {
                const branches = try self.arena.alloc(Expression.Case.Branch, case.branches.len);
                for (branches, case.branches) |*branch, *from| {
                    branch.* = .{ .when = try self.expression(&from.when), .then = try self.expression(&from.then) };
                }
                return .{ .case = .{
                    .operand = if (case.operand) |operand| try self.node(operand) else null,
                    .branches = branches,
                    .otherwise = if (case.otherwise) |otherwise| try self.node(otherwise) else null,
                } };
            },
            .collate => |collate| return .{ .collate = .{ .operand = try self.node(collate.operand), .collation = collate.collation } },
            .cast => |cast| return .{ .cast = .{ .operand = try self.node(cast.operand), .type_name = cast.type_name } },
            .call => |call| {
                const allowed_aggregate = self.allows_aggregate;
                const allowed_calls = self.allows_calls;
                defer {
                    self.allows_aggregate = allowed_aggregate;
                    self.allows_calls = allowed_calls;
                }
                if (isAggregate(call.name.text, call.arguments.len)) {
                    if (!self.allows_calls) return error.MisusedAggregate;
                    self.has_aggregate = true;
                    self.allows_aggregate = false;
                    self.allows_calls = false;
                }
                return .{ .call = .{
                    .name = call.name,
                    .arguments = try self.list(call.arguments),
                    .has_star = call.has_star,
                    .is_distinct = call.is_distinct,
                } };
            },
        }
    }

    fn node(self: *Resolver, written: *const Written) Error!*const Expression {
        return self.keep(try self.expression(written));
    }

    fn keep(self: *Resolver, value: Expression) Allocator.Error!*const Expression {
        const created = try self.arena.create(Expression);
        created.* = value;
        return created;
    }

    fn list(self: *Resolver, written: []const Written) Error![]const Expression {
        const items = try self.arena.alloc(Expression, written.len);
        for (items, written) |*item, *from| item.* = try self.expression(from);
        return items;
    }
};

/// The value of a term of `ORDER BY` or `GROUP BY` that is a whole number, with any signs before it.
/// sqlite3 takes a number that does not fit in 32 bits as an ordinary constant, so this is null for it.
pub fn wholeNumber(arena: Allocator, written: *const Written) Allocator.Error!?i64 {
    switch (written.*) {
        .number => |digits| {
            const number = readNumber(arena, digits, false) catch |err| switch (err) {
                error.HexTooBig, error.Unreadable => return null,
                error.OutOfMemory => |e| return e,
            };
            return switch (number.value) {
                .integer => |integer| if (integer >= 0 and integer <= std.math.maxInt(i32)) integer else null,
                else => null,
            };
        },
        .unary => |unary| return switch (unary.operator) {
            .plus => wholeNumber(arena, unary.operand),
            .negate => -(try wholeNumber(arena, unary.operand) orelse return null),
            else => null,
        },
        else => return null,
    }
}

/// Whether a call of `name` with this many arguments is one of an aggregate function. A `*` counts as no
/// argument. With one argument, `max` and `min` are.
pub fn isAggregate(name: []const u8, argument_count: usize) bool {
    const functions = [_]struct { name: []const u8, min_arguments: usize = 1, max_arguments: usize = 1 }{
        .{ .name = "avg" },
        .{ .name = "count", .min_arguments = 0 },
        .{ .name = "group_concat", .max_arguments = 2 },
        .{ .name = "json_group_array" },
        .{ .name = "json_group_object", .min_arguments = 2, .max_arguments = 2 },
        .{ .name = "jsonb_group_array" },
        .{ .name = "jsonb_group_object", .min_arguments = 2, .max_arguments = 2 },
        .{ .name = "max" },
        .{ .name = "min" },
        .{ .name = "string_agg", .min_arguments = 2, .max_arguments = 2 },
        .{ .name = "sum" },
        .{ .name = "total" },
    };
    for (functions) |function| {
        if (eqlName(name, function.name)) return argument_count >= function.min_arguments and argument_count <= function.max_arguments;
    }
    return false;
}

/// What is left of an expression that sqlite3 replaces with 0 while it reads the text, before it looks
/// up any names. So a name in it can be one that does not exist.
const dropped: Expression = .{ .number = "0" };

/// What sqlite3 knows about an expression right after reading it. It replaces these with a number:
///
/// * `a AND b` with 0, if one side is 0 and there is no function on either side.
/// * `a IN ()` with 0, if there is no function in `a`.
/// * `a ISNULL` and `a NOTNULL`, if `a` is a constant other than NULL, with any signs before it.
///
/// It also does so with `a NOT IN ()`, but that has the same tree as `NOT (a IN ())`, where it does not.
/// This makes a difference only below an `ISNULL`, and is then taken as the second.
const Outline = struct {
    is_zero: bool = false,
    /// Whether `ISNULL` on this is known.
    is_constant: bool = false,
    /// Whether there is a function that sqlite3 sees from outside. It does not see one below a `COLLATE`.
    has_function: bool = false,

    fn of(written: *const Written) Outline {
        switch (written.*) {
            .null, .name, .variable, .collate => return .{},
            .text, .blob => return .{ .is_constant = true },
            .number => |digits| return .{ .is_constant = true, .is_zero = isWrittenZero(digits) },
            .unary => |unary| {
                const operand: Outline = .of(unary.operand);
                switch (unary.operator) {
                    .negate, .plus => return .{ .is_constant = operand.is_constant, .has_function = operand.has_function },
                    .is_null, .not_null => if (operand.is_constant) return .ofTruth(unary.operator == .not_null),
                    .not, .bit_not => {},
                }
                return .{ .has_function = operand.has_function };
            },
            .binary => |binary| {
                const left: Outline = .of(binary.left);
                const right: Outline = .of(binary.right);
                const has_function = left.has_function or right.has_function;
                switch (binary.operator) {
                    .@"and" => if (!has_function and (left.is_zero or right.is_zero)) return .ofTruth(false),
                    .is, .is_not => if (left.is_constant and binary.right.* == .null) return .ofTruth(binary.operator == .is_not),
                    // These are functions for sqlite3, and so are `LIKE` and `GLOB`.
                    .arrow, .long_arrow => return .{ .has_function = true },
                    else => {},
                }
                return .{ .has_function = has_function };
            },
            .match, .call => return .{ .has_function = true },
            .between => |between| return .{ .has_function = hasFunction(between.value) or hasFunction(between.lower) or hasFunction(between.upper) },
            .in => |in| {
                var has_function = hasFunction(in.value);
                if (in.items.len == 0 and !has_function) return .ofTruth(false);
                for (in.items) |*item| has_function = has_function or hasFunction(item);
                return .{ .has_function = has_function };
            },
            .case => |case| {
                var has_function = if (case.operand) |operand| hasFunction(operand) else false;
                for (case.branches) |*branch| has_function = has_function or hasFunction(&branch.when) or hasFunction(&branch.then);
                if (case.otherwise) |otherwise| has_function = has_function or hasFunction(otherwise);
                return .{ .has_function = has_function };
            },
            .cast => |cast| return .{ .has_function = hasFunction(cast.operand) },
        }
    }

    fn ofTruth(value: bool) Outline {
        return .{ .is_constant = true, .is_zero = !value };
    }

    fn hasFunction(written: *const Written) bool {
        return Outline.of(written).has_function;
    }
};

/// The rows of `sqlite_schema` for the tests.
fn testEntries(arena: Allocator) ![]const Entry {
    const tables = [_][2][]const u8{
        .{ "t", "CREATE TABLE t(i INTEGER PRIMARY KEY, a TEXT COLLATE nocase, \"B c\")" },
        .{ "u", "CREATE TABLE u(rowid TEXT, oid INT, v)" },
        .{ "w", "CREATE TABLE w(k PRIMARY KEY, v) WITHOUT ROWID" },
        .{ "bad", "CREATE TABLE bad(" },
    };
    var entries: std.ArrayList(Entry) = .empty;
    for (tables) |table| try entries.append(arena, .{
        .object = .{ .table = if (try parseDefinition(arena, table[1])) |definition| .{ .definition = definition } else .unreadable },
        .name = table[0],
        .table_name = table[0],
        .root_page = 2,
        .sql = table[1],
    });
    try entries.append(arena, .{ .object = .{ .table = .virtual }, .name = "virtual", .table_name = "virtual", .root_page = 0, .sql = null });
    try entries.append(arena, .{ .object = .view, .name = "view", .table_name = "view", .root_page = 0, .sql = null });
    try entries.append(arena, .{ .object = .index, .name = "ta", .table_name = "t", .root_page = 3, .sql = null });
    return entries.items;
}

fn resolveSource(arena: Allocator, source: []const u8) !Query {
    var reader: Reader = .init(arena, source);
    const select = (try reader.next()).?;
    return resolve(arena, &select, try testEntries(arena));
}

/// Checks the expressions of the resolved `source`, in the order of `Query`, with a `;` before each clause and each condition of a join.
fn expectResolved(expected: []const u8, source: []const u8) !void {
    errdefer std.debug.print("source: {s}\n", .{source});
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const query = try resolveSource(arena.allocator(), source);
    var out: Io.Writer.Allocating = .init(arena.allocator());
    for (query.columns, 0..) |column, i| try out.writer.print("{s}{f}", .{ if (i == 0) "" else ", ", &column.expression });
    for (query.tables, 0..) |*table, i| switch (table.condition) {
        .none => {},
        .on => |conditions| for (conditions) |condition| try out.writer.print("; t{d} on {f}", .{ i, condition }),
        .equal => |pairs| for (pairs) |pair| try out.writer.print("; {f} = {f}", .{ pair.left, pair.right }),
    };
    if (query.where) |*where| try out.writer.print("; where {f}", .{where});
    for (query.moved) |condition| try out.writer.print("; moved {f}", .{condition});
    for (query.group_by, 0..) |*term, i| try out.writer.print("{s}{f}", .{ if (i == 0) "; group " else ", ", term });
    if (query.having) |*having| try out.writer.print("; having {f}", .{having});
    for (query.order_by, 0..) |term, i| try out.writer.print("{s}{f}", .{ if (i == 0) "; order " else ", ", &term.expression });
    if (query.limit) |*limit| try out.writer.print("; limit {f}", .{&limit.count});
    try testing.expectEqualStrings(expected, out.written());
}

fn expectRefused(expected: Error, sources: []const []const u8) !void {
    for (sources) |source| {
        errdefer std.debug.print("source: {s}\n", .{source});
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        try testing.expectError(expected, resolveSource(arena.allocator(), source));
    }
}

test "resolve: columns and the rowid" {
    for ([_][2][]const u8{
        .{ "rowid, c1, c2", "SELECT i, a, \"B c\" FROM t" },
        .{ "c1, c1, c1, c1, c2", "SELECT A, \"A\", [a], `A`, 'T'.'b C' FROM t" },
        .{ "c1, c1, c1", "SELECT t.a, T.a, main.t.a FROM t" },
        .{ "c1, c1, rowid", "SELECT x.a, MAIN.X.a, X.rowid FROM t AS x" },
        .{ "rowid, rowid, rowid, rowid", "SELECT rowid, OID, \"_rowid_\", t.[RowId] FROM t" },
        .{ "c0, c1, rowid", "SELECT rowid, oid, _rowid_ FROM u" },
        .{ "rowid, c1, c2, 1, rowid, c1, c2", "SELECT *, 1, T.* FROM main.T" },
        .{ "c0, c1", "SELECT x.* FROM w x" },
        .{ "abs(c1), CASE c1 WHEN rowid THEN c2 ELSE c1 END", "SELECT abs(a), CASE a WHEN i THEN \"b c\" ELSE a END FROM t" },
        .{ "(c1 BETWEEN rowid AND 2), (c1 IN (rowid, 'a'))", "SELECT a BETWEEN i AND 2, a IN (i, 'a') FROM t" },
        .{ "(c1 LIKE 'x' ESCAPE c2), CAST((-rowid) AS \"INT\")", "SELECT a LIKE 'x' ESCAPE [B c], CAST(-i AS INT) FROM t" },
    }) |case| try expectResolved(case[0], case[1]);
}

test "resolve: a table in parentheses is answered, and more than one table is not" {
    for ([_][2][]const u8{
        .{ "c1", "SELECT t.a FROM (t)" },
        .{ "rowid, c1, c2, c1", "SELECT *, x.a FROM ((main.t AS u) AS x)" },
    }) |case| try expectResolved(case[0], case[1]);
    try expectRefused(error.UnknownTable, &.{ "SELECT 1 FROM (nope)", "SELECT u.* FROM (t AS u) AS x" });
    // Several tables are joined, but not those in parentheses.
    try expectResolved("1", "SELECT 1 FROM t, u");
    try expectResolved("c1; t1 on (rowid = t1.c2)", "SELECT t.a FROM t JOIN u ON t.i = u.v");
    try expectRefused(error.UnknownJoinColumn, &.{"SELECT 1 FROM t LEFT JOIN u USING (v)"});
    try expectResolved("1", "SELECT 1 FROM t NATURAL FULL JOIN u");
    try expectRefused(error.Unsupported, &.{ "SELECT 1 FROM t JOIN (u JOIN w)", "SELECT x.a FROM (t CROSS JOIN u) AS x" });
}

test "resolve: the names of joined tables" {
    for ([_][2][]const u8{
        .{ "c1, t1.c2, t1.c2, t1.c0, rowid", "SELECT a, v, u.v, main.U.rowid, t.oid FROM t, u" },
        .{ "rowid, t1.rowid, c1, t1.c1", "SELECT x.i, y.i, x.a, main.Y.a FROM t x JOIN t AS y" },
        // Only one of these has a rowid, or a column with the name.
        .{ "t1.rowid, t1.rowid", "SELECT rowid, _rowid_ FROM w, t" },
        .{ "t1.c0, t1.c1", "SELECT rowid, oid FROM t, u" },
        // Each `*` has the tables in their order, and a name can be that of several tables.
        .{ "rowid, c1, c2, t1.c0, t1.c1", "SELECT * FROM t, w" },
        .{ "t1.c0, t1.c1, rowid, c1, c2, 1", "SELECT w.*, t.*, 1 FROM t, w" },
        .{ "rowid, c1, c2, t1.c0, t1.c1", "SELECT x.* FROM t x, w x" },
        .{ "rowid, c1, c2, t1.rowid, t1.c1, t1.c2; order rowid", "SELECT * FROM t x, t y ORDER BY i" },
        .{ "c1; t1 on (c1 = t1.c1); where t1.c0; group t1.c1; having c1; order t1.c0", "SELECT a FROM t JOIN w ON a = v WHERE k GROUP BY v HAVING a ORDER BY k" },
        // An `ON` can use the names of the result.
        .{ "(rowid + 1); t1 on ((rowid + 1) = t1.c0)", "SELECT i + 1 AS n FROM t LEFT JOIN w ON n = k" },
    }) |case| try expectResolved(case[0], case[1]);
    try expectRefused(error.AmbiguousColumn, &.{
        "SELECT v FROM u, w",              "SELECT i FROM t x, t y",                      "SELECT t.i FROM t, t",                   "SELECT * FROM t, t",
        "SELECT t.* FROM t, t",            "SELECT x.* FROM u x, w x",                    "SELECT _rowid_ FROM t, u",               "SELECT t.rowid FROM t, t",
        // A name of the result does not help, except alone in an `ORDER BY`.
        "SELECT 1 AS v FROM u, w WHERE v", "SELECT 1 AS _rowid_ FROM t, u WHERE _rowid_", "SELECT 1 AS v FROM u, w ORDER BY v + 1", "SELECT 1 FROM u, w GROUP BY v",
        "SELECT 1 FROM u JOIN w ON v",     "SELECT count(v) FROM u, w",
    });
    try expectResolved("1; order 1", "SELECT 1 AS v FROM u, w ORDER BY v");
    try expectRefused(error.UnknownColumn, &.{ "SELECT nope FROM t, u", "SELECT z.i FROM t, u", "SELECT w.rowid FROM t, w", "SELECT u.a FROM t, u", "SELECT temp.t.a FROM t, u", "SELECT 1 FROM t, u LIMIT a", "SELECT t.a FROM t x, u" });
    try expectRefused(error.UnknownTable, &.{ "SELECT 1 FROM t, nope", "SELECT z.* FROM t, u", "SELECT t.* FROM t x, u" });
    try expectRefused(error.UnknownIndex, &.{"SELECT 1 FROM t, u INDEXED BY ta"});
}

test "resolve: USING and NATURAL make one column of several" {
    for ([_][2][]const u8{
        .{ "c2; c2 = t1.c1", "SELECT v FROM u JOIN w USING (v)" },
        .{ "t1.c1, c2; c2 = t1.c1", "SELECT w.v, u.v FROM u LEFT JOIN w USING ('V')" },
        .{ "c0, c1, c2, t1.c0; c2 = t1.c1", "SELECT * FROM u JOIN w USING (v)" },
        .{ "c0, c1, c2, t1.c0, t1.c1; c2 = t1.c1", "SELECT u.*, w.* FROM u NATURAL JOIN w" },
        .{ "rowid, c1, c2, t1.c1, t1.c2; rowid = t1.rowid", "SELECT * FROM t x JOIN t y USING (i)" },
        // The same table twice is no problem if all of its columns are shared.
        .{ "c0, c1; c0 = t1.c0; c1 = t1.c1", "SELECT * FROM w NATURAL JOIN w" },
        // Without a `RIGHT` or `FULL JOIN`, the first of several is compared.
        .{ "1; c2 = t2.c1", "SELECT 1 FROM u, u x JOIN w USING (v)" },
        .{ "c2; c2 = t1.c1; c2 = t2.c1", "SELECT v FROM u JOIN w USING (v) JOIN w x USING (v)" },
        // On the right of a `RIGHT JOIN`, only its own column always has the value.
        .{ "t1.c1, c2; c2 = t1.c1", "SELECT v, u.v FROM u RIGHT JOIN w USING (v)" },
        .{ "c0, c1, t1.c1, t1.c0; c2 = t1.c1", "SELECT * FROM u RIGHT JOIN w USING (v)" },
        .{ "c0, c1, c2; c2 = t1.c1", "SELECT u.* FROM u RIGHT JOIN w USING (v)" },
        .{ "coalesce(c2, t1.c1), t1.c1; c2 = t1.c1", "SELECT v, w.v FROM u FULL JOIN w USING (v)" },
        .{ "c0, c1, coalesce(c2, t1.c1), t1.c0; c2 = t1.c1", "SELECT * FROM u NATURAL FULL JOIN w" },
        .{ "coalesce(c2, t1.c1, t2.c1); c2 = t1.c1; coalesce(c2, t1.c1) = t2.c1", "SELECT v FROM u FULL JOIN w USING (v) FULL JOIN w x USING (v)" },
        .{ "coalesce(t1.c1, t2.c1); c2 = t1.c1; coalesce(c2, t1.c1) = t2.c1", "SELECT v FROM u RIGHT JOIN w USING (v) FULL JOIN w x USING (v)" },
        .{ "coalesce(c2, t1.c1); c2 = t1.c1; coalesce(c2, t1.c1) = t2.c1", "SELECT v FROM u FULL JOIN w USING (v) JOIN w x USING (v)" },
        .{ "t2.c1; c2 = t1.c1; coalesce(c2, t1.c1) = t2.c1", "SELECT v FROM u JOIN w USING (v) RIGHT JOIN w x USING (v)" },
        // Two tables with one name are told apart no better than without it.
        .{ "coalesce(c0, t1.c0), coalesce(c1, t1.c1); c0 = t1.c0; c1 = t1.c1", "SELECT w.k, w.v FROM w NATURAL FULL JOIN w" },
    }) |case| try expectResolved(case[0], case[1]);
    try expectRefused(error.UnknownJoinColumn, &.{
        "SELECT 1 FROM t JOIN u USING (a)", "SELECT 1 FROM t JOIN u USING (v)", "SELECT 1 FROM t x JOIN t y USING (rowid)", "SELECT 1 FROM u JOIN w USING (v, nope)",
    });
    try expectRefused(error.AmbiguousColumn, &.{
        "SELECT v FROM u JOIN w USING (v), u x",    "SELECT v FROM u, u x JOIN w USING (v)",              "SELECT 1 FROM u, u x RIGHT JOIN w USING (v)",
        "SELECT 1 FROM u, u x NATURAL FULL JOIN w", "SELECT 1 FROM u, u x JOIN w USING (v) RIGHT JOIN t", "SELECT v FROM u FULL JOIN w USING (v) JOIN w x",
    });
}

test "resolve: whether merged columns are the same depends on their tables" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const query = try resolveSource(arena.allocator(), "SELECT u.v, v, 1 FROM u FULL JOIN w USING (v) GROUP BY v, u.v, w.v");
    try testing.expectEqualDeep(@as([]const ?usize, &.{ 1, 0, null }), query.group_columns);
}

test "resolve: an ON can use a later table only if no outer join is in the way" {
    for ([_][2][]const u8{
        .{ "1; t1 on (rowid = t2.c0)", "SELECT 1 FROM t JOIN u ON i = k JOIN w" },
        .{ "1; t1 on t2.c0", "SELECT 1 FROM t CROSS JOIN u ON k LEFT JOIN w" },
        .{ "1; t2 on t3.rowid", "SELECT 1 FROM t LEFT JOIN u JOIN w ON y.i JOIN t y" },
        .{ "1; t1 on t1.c2; t2 on (c1 = t1.c2)", "SELECT 1 FROM t LEFT JOIN u ON u.v RIGHT JOIN w ON a = u.v" },
        .{ "t2.c0; t1 on 0", "SELECT k FROM t LEFT JOIN u ON k AND 0 JOIN w" },
        .{ "t2.c0; t1 on c1", "SELECT k FROM t LEFT JOIN u ON a JOIN w" },
        .{ "abs(t2.c0); moved abs(t2.c0)", "SELECT abs(k) AS n FROM t LEFT JOIN u ON n JOIN w" },
    }) |case| try expectResolved(case[0], case[1]);
    try expectRefused(error.TableNotJoinedYet, &.{
        "SELECT 1 FROM t LEFT JOIN u ON k JOIN w",                            "SELECT 1 FROM t RIGHT JOIN u ON k JOIN w",               "SELECT 1 FROM t FULL JOIN u ON 1 OR k JOIN w",
        "SELECT 1 FROM t JOIN u ON w.k JOIN w RIGHT JOIN w x ON 1 WHERE x.k", "SELECT 1 FROM t JOIN u ON k FULL JOIN w",                "SELECT 1 FROM t RIGHT JOIN u JOIN u x ON k JOIN w",
        // Also through a name of the result, unless that is all.
        "SELECT abs(k) AS n FROM t LEFT JOIN u ON +n JOIN w",                 "SELECT k AS n FROM t LEFT JOIN u ON n COLLATE x JOIN w", "SELECT k AS n FROM t LEFT JOIN u ON n AND 1 JOIN w",
    });
    // Unknown names are found first.
    try expectRefused(error.UnknownColumn, &.{"SELECT 1 FROM t LEFT JOIN u ON k JOIN w ORDER BY nope"});
}

test "resolve: a name of the result that is a whole condition of an ON is moved to the WHERE" {
    for ([_][2][]const u8{
        .{ "c1; where rowid; moved c1", "SELECT a AS n FROM t LEFT JOIN u ON n WHERE i" },
        .{ "c1; t1 on 1; t1 on t1.c2; moved c1; moved (c1 COLLATE \"x\")", "SELECT a AS n FROM t LEFT JOIN u ON (1 AND n) COLLATE y AND (v AND n COLLATE x)" },
        .{ "c1; t1 on (+c1); t1 on (c1 OR 0); t1 on (NOT c1)", "SELECT a AS n FROM t LEFT JOIN u ON +n AND (n OR 0) AND NOT n" },
        // What is behind the name is not divided, and a column comes first.
        .{ "(c1 AND 1); moved (c1 AND 1)", "SELECT a AND 1 AS n FROM t FULL JOIN u ON n" },
        .{ "rowid; t1 on t1.c2", "SELECT i AS v FROM t LEFT JOIN u ON v" },
    }) |case| try expectResolved(case[0], case[1]);
}

test "resolve: there can be 64 tables" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const more: [max_read_tables][]const u8 = @splat(", w");
    for ([_]struct { []const u8, usize, ?Error }{
        .{ "1", max_tables, null },
        .{ "1", max_tables + 1, error.TooManyTables },
        // Up to 200 tables, unknown names are found first.
        .{ "nope", max_read_tables, error.UnknownColumn },
        .{ "nope", max_read_tables + 1, error.TooManyTables },
    }) |case| {
        const result, const count, const refusal = case;
        const source = try std.mem.concat(arena.allocator(), u8, &.{ "SELECT ", result, " FROM t", try std.mem.concat(arena.allocator(), u8, more[0 .. count - 1]) });
        const resolved = resolveSource(arena.allocator(), source);
        if (refusal) |err| try testing.expectError(err, resolved) else try testing.expectEqual(count, (try resolved).tables.len);
    }
}

test "resolve: each table of a merged column counts for the size of the statement" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const joins: [max_tables - 1][]const u8 = @splat(" NATURAL FULL JOIN w");
    const names: [max_columns / 2][]const u8 = @splat("v, ");
    const from = try std.mem.concat(arena.allocator(), u8, &.{ "1 FROM w", try std.mem.concat(arena.allocator(), u8, &joins) });
    const columns = try std.mem.concat(arena.allocator(), u8, &names);
    const query = try resolveSource(arena.allocator(), try std.mem.concat(arena.allocator(), u8, &.{ "SELECT ", columns, from }));
    try testing.expectEqual(1 + max_tables, query.columns[0].part_count);
    // The names of the result count again, each with all of these.
    const sums: [max_parts / max_tables][]const u8 = @splat("(v), ");
    const in = try std.mem.concat(arena.allocator(), u8, &.{ "SELECT 1 IN (", try std.mem.concat(arena.allocator(), u8, &sums), "1), ", from });
    try testing.expectError(error.StatementTooLarge, resolveSource(arena.allocator(), in));
}

test "resolve: true and false are names first" {
    try expectResolved("TRUE, FALSE", "SELECT true, False");
    try expectResolved("1; where (2 IS 1); order 1", "SELECT 1 AS true WHERE 2 IS true ORDER BY true");
    try expectResolved("TRUE; where (2 IS TRUE)", "SELECT true AS n WHERE 2 IS n");
    try expectRefused(error.UnknownColumn, &.{ "SELECT \"true\"", "SELECT [true]", "SELECT t.true FROM t" });
}

test "resolve: names of the result" {
    for ([_][2][]const u8{
        // In an expression, the column of the table is first. A name alone in `ORDER BY` is the other way round.
        .{ "(rowid + 1); where (rowid = 1)", "SELECT i + 1 AS i FROM t WHERE i = 1" },
        .{ "(-rowid); group rowid; order (-rowid), (rowid + 0)", "SELECT -i AS i FROM t GROUP BY i ORDER BY i, i + 0" },
        .{ "(-rowid); order rowid, ((-rowid) COLLATE \"x\")", "SELECT -i AS \"I\" FROM t ORDER BY t.i, (i COLLATE y) COLLATE x" },
        .{ "rowid; where (rowid = 1); group rowid; having rowid", "SELECT i AS z FROM t WHERE \"Z\" = 1 GROUP BY z HAVING [z]" },
        // The first one counts, and so do the names from a `*`.
        .{ "1, 2; where 1; order 1", "SELECT 1 AS n, 2 AS n WHERE n ORDER BY n" },
        .{ "rowid, c1, c2, 1; order c1", "SELECT *, 1 AS a FROM t ORDER BY a" },
        .{ "1, rowid, c1, c2; order 1", "SELECT 1 AS a, * FROM t ORDER BY a" },
        // A column hides the rowid, but an alias does not, except in `ORDER BY`.
        .{ "c1; where rowid; order c1", "SELECT a AS rowid FROM t WHERE rowid ORDER BY rowid" },
        .{ "c1; where c1", "SELECT v AS rowid FROM w WHERE rowid" },
        .{ "1; order 'n'", "SELECT 1 AS n ORDER BY 'n'" },
    }) |case| try expectResolved(case[0], case[1]);
    try expectRefused(error.UnknownColumn, &.{ "SELECT 1 AS a, a", "SELECT 1 AS n FROM t WHERE t.n", "SELECT 1 AS n LIMIT n", "SELECT i FROM t LIMIT i", "SELECT i FROM t LIMIT 1 OFFSET i" });
}

test "resolve: names of the columns of the result" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const query = try resolveSource(arena.allocator(), "SELECT *, a, count(*) + 1 AS N, max(1, 2) FROM t INDEXED BY TA");
    const expected = [_]struct { ?[]const u8, bool }{ .{ "i", false }, .{ "a", false }, .{ "B c", false }, .{ null, false }, .{ "N", true }, .{ null, false } };
    try testing.expectEqual(expected.len, query.columns.len);
    for (expected, query.columns) |want, column| {
        try testing.expectEqualDeep(want[0], column.name);
        try testing.expectEqual(want[1], column.has_aggregate);
    }
    try testing.expectEqualStrings("t", query.tables[0].entry.name);
    try testing.expectEqualStrings("nocase", query.tables[0].definition.columns[1].collation);
    try testing.expectEqualStrings("TA", query.tables[0].index.only);
}

test "resolve: numbers in ORDER BY and GROUP BY" {
    for ([_][2][]const u8{
        .{ "rowid, c1; order c1, rowid, (c1 COLLATE \"x\")", "SELECT i, a FROM t ORDER BY 2, - -1, (+0x2 COLLATE y) COLLATE x" },
        .{ "rowid, c1; group c1, rowid", "SELECT i, a FROM t GROUP BY 0_2, 001" },
        .{ "rowid; order (1 + 0), 2.0, '2', 2147483648, 0x80000000, 0x10000000000000000, (+(2 COLLATE \"x\"))", "SELECT i FROM t ORDER BY 1 + 0, 2.0, '2', 2147483648, 0x80000000, 0x10000000000000000, +(2 COLLATE x)" },
        .{ "rowid; order (~1), TRUE", "SELECT i FROM t ORDER BY ~1, true" },
    }) |case| try expectResolved(case[0], case[1]);
    try expectRefused(error.OutOfRange, &.{
        "SELECT i FROM t ORDER BY 2",           "SELECT i FROM t ORDER BY -1", "SELECT i FROM t ORDER BY 0", "SELECT i FROM t ORDER BY 1, 2 COLLATE x",
        "SELECT i FROM t ORDER BY 2147483647",  "SELECT i FROM t GROUP BY 2",  "SELECT * FROM t ORDER BY 4", "SELECT i FROM t ORDER BY 0x7fffffff",
        "SELECT i FROM t ORDER BY -2147483647",
    });
}

test "resolve: an alias of an aggregate function is refused where there can be none" {
    try expectResolved("count(*); group c1; having (max(count(*), 1) > 1); order count(*), abs(count(*))", "SELECT count(*) AS n FROM t GROUP BY a HAVING max(n, 1) > 1 ORDER BY n, abs(n)");
    // With one argument, `max` is an aggregate function, and what is in it is allowed again after it.
    try expectResolved("count(*); order (max(c1) + count(*))", "SELECT count(*) AS n FROM t ORDER BY max(a) + n");
    try expectResolved("max(c1, 1); where max(c1, 1); group max(c1, 1)", "SELECT max(a, 1) AS n FROM t WHERE n GROUP BY n");
    try expectRefused(error.MisusedAlias, &.{
        "SELECT count(*) AS n FROM t WHERE n",         "SELECT 1 + Sum(i) AS n FROM t WHERE n > 1 GROUP BY a", "SELECT count() AS n FROM t GROUP BY n",
        "SELECT count(*) AS n FROM t GROUP BY 1",      "SELECT count(*) AS n FROM t GROUP BY n + 1",           "SELECT i, group_concat(a, i) FROM t GROUP BY 2 COLLATE x",
        "SELECT count(*) AS n FROM t ORDER BY max(n)", "SELECT max(i) AS n FROM t GROUP BY a HAVING min(n)",   "SELECT count(*) AS n FROM t ORDER BY total(abs(n))",
    });
}

test "resolve: an aggregate function is refused where there can be none" {
    try expectRefused(error.MisusedAggregate, &.{
        "SELECT i FROM t WHERE count(*)",           "SELECT i FROM t WHERE 1 OR sum(i)",            "SELECT 1 WHERE max(1)",
        "SELECT sum(count(*)) FROM t",              "SELECT sum(abs(max(i))) FROM t",               "SELECT i FROM t ORDER BY sum(count(*))",
        "SELECT i FROM t LIMIT count(*)",           "SELECT count(*) FROM t LIMIT 1 OFFSET min(1)", "SELECT i FROM t GROUP BY sum(i)",
        "SELECT count(*) FROM t WHERE sum(max(i))",
    });
    // sqlite3 refuses these only if the value matters.
    try expectResolved("count(*); where (1 OR count(*))", "SELECT count(*) FROM t WHERE 1 OR count(*)");
    try expectResolved("rowid; order sum(rowid)", "SELECT i FROM t ORDER BY sum(i)");
    // What comes after an aggregate function is not in it.
    try expectResolved("max(sum(rowid), count(*))", "SELECT max(sum(i), count(*)) FROM t");
}

test "resolve: a HAVING needs a GROUP BY or an aggregate function in the result" {
    try expectResolved("count(*); having (rowid > 2)", "SELECT count(*) FROM t HAVING i > 2");
    try expectResolved("rowid; group c1; having c1", "SELECT i FROM t GROUP BY a HAVING a");
    // This comes before the mistakes in the other conditions.
    try expectRefused(error.MisusedHaving, &.{ "SELECT i FROM t HAVING i > 2", "SELECT i FROM t HAVING count(*)", "SELECT 1 HAVING 1", "SELECT i FROM t WHERE nope HAVING nope ORDER BY count(*)" });
}

test "resolve: a term of the GROUP BY can be the same as a column of the result" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // Without a number, it is the last one.
    const query = try resolveSource(arena.allocator(), "SELECT -i AS n, a, -i, count(*) FROM t GROUP BY 1, n, a, -rowid, a COLLATE x, 2 COLLATE x, abs(a)");
    try testing.expectEqualDeep(@as([]const ?usize, &.{ 0, 2, 1, 2, null, 1, null }), query.group_columns);
}

test "resolve: only a written 0 or false is known to be false" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const query = try resolveSource(arena.allocator(), "SELECT 0, 00, 0x0, false, nope AND 0, 1, 0.0, 0_0, -0, true, NULL, '0', 0 + 0, i FROM t");
    for (query.columns, 0..) |*column, i| {
        errdefer std.debug.print("column: {d}\n", .{i});
        try testing.expectEqual(i < 5, isWrittenFalse(&column.expression));
    }
}

test "resolve: expressions are the same if they are written in the same way" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const sources = [_][]const u8{
        "NULL",     "1",               "1.0",     "'1'",                      "'a'",                    "'A'",                           "x'61'",            "i",           "a",                 "true",
        "?1",       "?2",              "-i",      "+i",                       "i + 1",                  "1 + i",                         "i LIKE 1",         "i GLOB 1",    "i LIKE 1 ESCAPE 1", "i BETWEEN 1 AND 2",
        "i IN (1)", "i IN (1, 2)",     "i IN ()", "CASE i WHEN 1 THEN 2 END", "CASE WHEN 1 THEN 2 END", "CASE WHEN 1 THEN 2 ELSE 3 END", "a COLLATE nocase", "a COLLATE x", "CAST(i AS INT)",    "CAST(i AS TEXT)",
        "abs(i)",   "abs(DISTINCT i)", "abs(a)",  "sum(i)",                   "count(*)",
    };
    for (sources, 0..) |first, i| for (sources, 0..) |second, j| {
        errdefer std.debug.print("{s} and {s}\n", .{ first, second });
        const query = try resolveSource(arena.allocator(), try std.fmt.allocPrint(arena.allocator(), "SELECT {s}, {s} FROM t", .{ first, second }));
        try testing.expectEqual(i == j, isSame(&query.columns[0].expression, &query.columns[1].expression));
    };
    for ([_][]const u8{
        "SELECT SUM(i), sum(rowid) FROM t",             "SELECT count(), count(*) FROM t",                "SELECT a COLLATE X, A COLLATE x FROM t",
        "SELECT i + 10, i + 0x0A FROM t",               "SELECT i + 1_0.5, i + 10.5 FROM t",              "SELECT i + 2147483647, i + 02_147483647 FROM t",
        "SELECT i ISNULL, i IS NULL FROM t",            "SELECT i NOTNULL, i IS NOT NULL FROM t",         "SELECT i LIKE 1, LIKE(1, i) FROM t",
        "SELECT i GLOB a || 1, glob(a || 1, i) FROM t", "SELECT i LIKE 1 ESCAPE a, like(1, i, a) FROM t",
    }) |source| {
        const query = try resolveSource(arena.allocator(), source);
        try testing.expect(isSame(&query.columns[0].expression, &query.columns[1].expression));
    }
    for ([_][]const u8{
        "SELECT i + 10.5, i + 10.50 FROM t",     "SELECT i + 1_0.5, i + 1_0.55 FROM t", "SELECT i + 4294967296, i + 04294967296 FROM t", "SELECT i + 0xFFFFFFFF, i + 4294967295 FROM t",
        "SELECT i ISNULL, i IS NOT NULL FROM t", "SELECT i IS NULL, a IS NULL FROM t",  "SELECT i LIKE 1, like(i, 1) FROM t",            "SELECT i LIKE 1, like(1, i, a) FROM t",
        "SELECT i LIKE 1, glob(1, i) FROM t",
    }) |source| {
        errdefer std.debug.print("source: {s}\n", .{source});
        const query = try resolveSource(arena.allocator(), source);
        try testing.expect(!isSame(&query.columns[0].expression, &query.columns[1].expression));
        try testing.expect(!isSame(&query.columns[1].expression, &query.columns[0].expression));
    }
    const query = try resolveSource(arena.allocator(), "SELECT a AS z, max(a) FROM t ORDER BY max(z)");
    try testing.expect(isSame(&query.columns[1].expression, &query.order_by[0].expression));
}

/// The columns that the terms of the `ORDER BY` of `source` stand for.
fn orderColumns(arena: Allocator, source: []const u8) ![]const ?usize {
    var reader: Reader = .init(arena, source);
    const select = (try reader.next()).?;
    const columns = try arena.alloc(?usize, select.order_by.len);
    @memset(columns, null);
    var combination: Combination = .{ .order_by = select.order_by, .columns = columns };
    var first = select;
    first.rest = &.{};
    first.order_by = &.{};
    const entries = try testEntries(arena);
    _ = try combination.resolve(arena, &first, .{ .entries = entries });
    for (select.rest) |*operand| _ = try combination.resolve(arena, &operand.select, .{ .entries = entries });
    try combination.finish();
    return columns;
}

test "resolve: the ORDER BY of combined SELECTs is about their columns" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { []const ?usize, []const u8 }{
        .{ &.{ 1, 0, 1 }, "SELECT 1, 2 UNION SELECT 3, 4 ORDER BY 2, +1, 0x2 COLLATE x" },
        // The first `SELECT` with a match counts, and there a name counts more than an expression.
        .{ &.{ 1, 0 }, "SELECT 1, 2 AS y UNION SELECT 3 AS y, 4 UNION SELECT 5 AS z, 6 AS z ORDER BY y, z" },
        .{ &.{ 1, 0 }, "SELECT i, a AS i FROM t UNION SELECT 1, 2 ORDER BY i, t.i" },
        .{ &.{ 0, 1 }, "SELECT i + 1, a COLLATE x FROM t UNION SELECT 1, 2 ORDER BY i + 1, a" },
        .{ &.{1}, "SELECT 1, 2 UNION SELECT a, i + 1 FROM t ORDER BY (i + 01) COLLATE y" },
    }) |case| {
        errdefer std.debug.print("source: {s}\n", .{case[1]});
        try testing.expectEqualSlices(?usize, case[0], try orderColumns(arena, case[1]));
    }
    for ([_]struct { Error, []const u8 }{
        .{ error.UnmatchedOrderTerm, "SELECT i FROM t UNION SELECT 1 ORDER BY a" },
        .{ error.UnmatchedOrderTerm, "SELECT 1 AS z UNION SELECT 1 ORDER BY z + 1" },
        .{ error.UnmatchedOrderTerm, "SELECT 1 UNION SELECT 1 ORDER BY nope(1)" },
        .{ error.OutOfRange, "SELECT 1 UNION SELECT 1 ORDER BY 2" },
        .{ error.ColumnCountMismatch, "SELECT 1 UNION SELECT 1 UNION SELECT 1, 2" },
        .{ error.UnknownColumn, "SELECT 1 UNION SELECT nope ORDER BY 1" },
    }) |case| {
        errdefer std.debug.print("source: {s}\n", .{case[1]});
        try testing.expectError(case[0], orderColumns(arena, case[1]));
    }
    // One of several is never looked up as if it was alone.
    try expectRefused(error.Unsupported, &.{"SELECT 1 UNION SELECT 2"});
}

test "resolve: names that nothing has are refused" {
    try expectRefused(error.UnknownColumn, &.{
        "SELECT nope FROM t",            "SELECT \"nope\" FROM t",                 "SELECT a",                   "SELECT rowid",        "SELECT rowid FROM w",
        "SELECT \"rowid\" FROM w",       "SELECT w._rowid_ FROM w",                "SELECT t.i FROM t AS x",     "SELECT u.i FROM t",   "SELECT main.t.i FROM t AS x",
        "SELECT temp.t.i FROM t",        "SELECT t.nope FROM t",                   "SELECT 1 FROM t WHERE nope", "SELECT 1 LIMIT nope", "SELECT 1 FROM t GROUP BY nope",
        "SELECT 1 FROM t ORDER BY nope", "SELECT 1 FROM t GROUP BY i HAVING nope", "SELECT abs(1 + nope)",
    });
    try expectRefused(error.UnknownTable, &.{ "SELECT 1 FROM nope", "SELECT 1 FROM temp.t", "SELECT 1 FROM ta", "SELECT x.*", "SELECT u.* FROM t", "SELECT t.* FROM t AS x" });
    try expectRefused(error.MissingTable, &.{"SELECT *"});
    try expectRefused(error.UnknownIndex, &.{ "SELECT 1 FROM t INDEXED BY nope", "SELECT 1 FROM u INDEXED BY ta", "SELECT 1 FROM t INDEXED BY t" });
    try expectRefused(error.Unsupported, &.{ "SELECT 1 FROM sqlite_schema", "SELECT 1 FROM main.\"SQLITE_master\"", "SELECT 1 FROM view", "SELECT 1 FROM virtual", "SELECT 1 FROM bad" });
}

test "resolve: names are not looked up in what is dropped" {
    for ([_][]const u8{
        "nope AND 0",           "0 AND nope",            "nope AND 0x0",               "nope AND (nope AND 00)",            "nope IN ()",
        "nope AND 1 IN ()",     "nope AND 5 ISNULL",     "nope AND -(+'a') IS NULL",   "nope AND (0 AND no) ISNULL",        "0 AND (abs(nope) COLLATE x)",
        "0 AND nope IN (1, 2)", "0 AND CAST(nope AS a)", "0 AND nope BETWEEN 1 AND 2", "0 AND CASE nope WHEN 1 THEN 2 END",
    }) |source| {
        const statement = try std.mem.concat(testing.allocator, u8, &.{ "SELECT ", source });
        defer testing.allocator.free(statement);
        try expectResolved("0", statement);
    }
    // It is a constant, not the number of a column.
    try expectResolved("1; order 0", "SELECT 1 ORDER BY nope AND 0");
    try expectRefused(error.UnknownColumn, &.{
        "SELECT nope AND 0.0",           "SELECT nope AND 0_0",                    "SELECT nope AND -0",                     "SELECT nope AND 1",
        "SELECT nope AND false",         "SELECT nope OR 0",                       "SELECT nope AND 5 NOTNULL",              "SELECT nope AND NULL ISNULL",
        "SELECT abs(nope) IN ()",        "SELECT 0 AND abs(nope)",                 "SELECT 0 AND nope LIKE 1",               "SELECT 0 AND nope -> 1",
        "SELECT 0 AND nope IN (abs(1))", "SELECT 0 AND NOT CAST(-abs(nope) AS a)", "SELECT 0 AND nope BETWEEN 1 AND abs(1)", "SELECT 0 AND CASE WHEN nope THEN 1 ELSE abs(1) END",
        "SELECT nope NOT IN (0)",        "SELECT nope AND 0 COLLATE x",
    });
}

test "resolve: a variable is neither a number of a column nor a known constant" {
    try expectResolved("rowid, ?1; where ?1; order ?2, (?3 COLLATE \"x\"); limit ?4", "SELECT i, ?1 AS n FROM t WHERE n ORDER BY ?, ? COLLATE x LIMIT ?");
    try expectResolved("0", "SELECT nope = ? AND 0");
    try expectRefused(error.UnknownColumn, &.{ "SELECT nope AND ?", "SELECT nope AND ? ISNULL" });
}

test "resolve: the deepest trees can be put into each other" {
    const signs: [max_depth - 1]u8 = @splat('~');
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const query = try resolveSource(arena.allocator(), "SELECT " ++ signs ++ "a AS n FROM t WHERE " ++ signs ++ "n");
    var depth: usize = 1;
    var next = &query.where.?;
    while (next.* == .unary) : (next = withoutAlias(next.unary.operand)) depth += 1;
    try testing.expectEqual(2 * max_depth - 1, depth);
    try testing.expectEqualDeep(Expression{ .name = .{ .column = .{ .index = 1 } } }, next.*);
}

test "resolve: running out of memory is reported without a leak" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator) !void {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            _ = try resolveSource(arena.allocator(), "SELECT *, abs(-i) AS n FROM t WHERE n GROUP BY 1, CASE a WHEN 1 THEN n END ORDER BY n COLLATE x, 2 LIMIT 1");
        }
    }.run, .{});
    // Without an arena in between, every single allocation fails once.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const entries = try testEntries(arena.allocator());
    var reader: Reader = .init(arena.allocator(), "SELECT *, abs(-i) AS n FROM t WHERE n IN (1, i) GROUP BY 1, CASE a WHEN 1 THEN n END ORDER BY n COLLATE x, 2 LIMIT 1");
    const select = (try reader.next()).?;
    var buffer: [64 * 1024]u8 = undefined;
    var count: usize = 0;
    while (true) : (count += 1) {
        var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
        var failing: testing.FailingAllocator = .init(fixed.allocator(), .{ .fail_index = count });
        const result = resolve(failing.allocator(), &select, entries);
        if (!failing.has_induced_failure) {
            _ = try result;
            break;
        }
        try testing.expectError(error.OutOfMemory, result);
    }
    try testing.expect(count > 10);
}

test "resolve: running out of memory in a join is reported" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const entries = try testEntries(arena.allocator());
    var reader: Reader = .init(arena.allocator(), "SELECT *, v FROM u FULL JOIN w USING (v) NATURAL FULL JOIN w x JOIN t ON v = a");
    const select = (try reader.next()).?;
    var buffer: [64 * 1024]u8 = undefined;
    var count: usize = 0;
    while (true) : (count += 1) {
        var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
        var failing: testing.FailingAllocator = .init(fixed.allocator(), .{ .fail_index = count });
        const result = resolve(failing.allocator(), &select, entries);
        if (!failing.has_induced_failure) {
            _ = try result;
            break;
        }
        try testing.expectError(error.OutOfMemory, result);
    }
    try testing.expect(count > 10);
}
