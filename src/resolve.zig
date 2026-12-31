//! Finds what the names in a `SELECT` statement stand for: a column of the table, the rowid, or
//! another column of the result. The rules are those of sqlite3 3.55.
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
const Reader = @import("sql_select.zig").Reader;
const Select = @import("sql_select.zig").Select;
const Tree = @import("sql_expression.zig").Tree;
const Written = @import("sql_expression.zig").Expression;
const testing = std.testing;
const eqlName = std.ascii.eqlIgnoreCase;

/// The most columns of the result, once each `*` is replaced by the columns of the table, and the most terms of an `ORDER BY`
/// or a `GROUP BY`. This is the default limit of sqlite3.
pub const max_columns = 2000;

/// The most parts of all expressions of a statement together, if each use of a name or number of a column of the result
/// counts as all parts of that column. A constant, a name, and an operator are one part each.
///
/// Without such names and numbers, a statement has no more parts than bytes, so one that is not longer than `query.max_len` never
/// has too many. With them, a short text could stand for more than fits in memory. sqlite3 has no such limit.
pub const max_parts = 1_000_000;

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
    /// The name or number of a column of the result that has an aggregate function in it, where there
    /// can be none: in `WHERE`, in `GROUP BY`, or in another aggregate function.
    MisusedAlias,
    /// An aggregate function where there can be none, as in another aggregate function.
    MisusedAggregate,
    /// A `HAVING`, but neither a `GROUP BY` nor an aggregate function in the result.
    MisusedHaving,
    /// A number in `ORDER BY` or `GROUP BY` that is not one of a column of the result.
    OutOfRange,
    /// There is more than one table, or the table is `sqlite_schema`, a view, a virtual table, or one whose statement cannot be read.
    Unsupported,
};

/// What a name stands for.
pub const Reference = union(enum) {
    /// The index of the column in `Definition.columns`. It is never the alias of the rowid.
    column: usize,
    /// Also the column that is an alias of the rowid.
    rowid,
    /// The word `true` or `false`. It is the number 1 or 0, but right after an `IS` or `IS NOT`, or
    /// with only a `COLLATE` around it there, it asks whether the left side is true or false.
    boolean: bool,
    /// The name of a column of the result inside an expression. It counts as the expression of that column,
    /// but a `COLLATE` in there does not count for the operators around the name.
    alias: *const Expression,

    /// Writes a column as `c` and its index, whatever its name is, and an alias as what it stands for.
    pub fn format(self: Reference, out: *Io.Writer) Io.Writer.Error!void {
        switch (self) {
            .column => |index| try out.print("c{d}", .{index}),
            .rowid => try out.writeAll("rowid"),
            .boolean => |value| try out.writeAll(if (value) "TRUE" else "FALSE"),
            .alias => |expression| try expression.format(out),
        }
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
/// matter.
pub fn isSame(first: *const Expression, second: *const Expression) bool {
    const a = withoutAlias(first);
    const b = withoutAlias(second);
    if (std.meta.activeTag(a.*) != std.meta.activeTag(b.*)) return false;
    // A tree can be deep and this calls itself, so it must not need much of the stack. Nothing is copied out of the trees, and what
    // has many parts has a function of its own.
    switch (a.*) {
        .null => return true,
        .number => |*digits| return std.mem.eql(u8, digits.*, b.number),
        .text => |*text| return std.mem.eql(u8, text.*, b.text),
        .blob => |*bytes| return std.mem.eql(u8, bytes.*, b.blob),
        .name => |*reference| return std.meta.eql(reference.*, b.name),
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
    /// There is at least one. Each `*` is replaced by the columns of the table.
    columns: []const Column,
    /// null if there is no `FROM`.
    table: ?Table,
    where: ?Expression,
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

    /// One column of the result.
    pub const Column = struct {
        expression: Expression,
        /// The name after `AS`, or that of the column if it comes from a `*`. null if there is neither.
        name: ?[]const u8,
        /// Whether there is an aggregate function in `expression`.
        has_aggregate: bool,
        /// How many parts `expression` has, as `max_parts` counts them.
        part_count: usize,
    };

    /// The table that the rows come from.
    pub const Table = struct {
        entry: *const Entry,
        definition: *const Definition,
        index: Select.IndexChoice,
    };

    /// One term of `ORDER BY`.
    pub const OrderTerm = struct {
        expression: Expression,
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

/// Finds what the names in `select` stand for. `entries` are all rows of `sqlite_schema`. The result is
/// owned by `arena` and also points into `select` and `entries`.
pub fn resolve(arena: Allocator, select: *const Select, entries: []const Entry) Error!Query {
    if (select.from.len > 1) return error.Unsupported;
    const source = if (select.from.len == 1) &select.from[0] else null;
    // Of several mistakes, the one that is found first is mostly the same as in sqlite3 with this order.
    const table = if (source) |only| switch (only.object) {
        .table => |*written| try findTable(written, entries),
        .group => return error.Unsupported,
    } else null;
    var without_names: Resolver = .{ .arena = arena, .allows_calls = false };
    const limit: ?Query.Limit = if (select.limit) |*limit| .{
        .count = try without_names.expression(&limit.count),
        .offset = if (limit.offset) |*offset| try without_names.expression(offset) else null,
    } else null;

    var resolver: Resolver = .{ .arena = arena, .table = table };
    if (source) |only| resolver.table_name = only.alias orelse only.object.table.name;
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
    resolver.allows_aggregate = true;
    resolver.allows_calls = true;
    if (@max(select.order_by.len, select.group_by.len) > max_columns) return error.TooManyColumns;
    const order_by = try arena.alloc(Query.OrderTerm, select.order_by.len);
    for (order_by, select.order_by) |*term, *written| term.* = .{
        .expression = (try resolver.term(&written.expression, .order)).expression,
        .is_descending = written.is_descending,
        .nulls = written.nulls,
    };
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

    return .{
        .is_distinct = select.is_distinct,
        .columns = resolver.columns,
        .table = table,
        .where = where,
        .group_by = group_by,
        .group_columns = group_columns,
        .having = having,
        .order_by = order_by,
        .limit = limit,
    };
}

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
        return .{ .entry = entry, .definition = &kind.definition, .index = source.index };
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

const Resolver = struct {
    arena: Allocator,
    /// null if there are no columns to use.
    table: ?Query.Table = null,
    /// What can come before the dot of a column.
    table_name: []const u8 = "",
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

    fn addParts(self: *Resolver, count: usize) error{StatementTooLarge}!void {
        // Neither is ever much more than `max_parts`, so the sum fits.
        self.part_count += count;
        if (self.part_count > max_parts) return error.StatementTooLarge;
    }

    fn resultColumns(self: *Resolver, written: []const Select.Column) Error![]const Query.Column {
        var columns: std.ArrayList(Query.Column) = .empty;
        for (written) |*column| switch (column.*) {
            .value => |*value| {
                if (columns.items.len == max_columns) return error.TooManyColumns;
                self.has_aggregate = false;
                const parts_before = self.part_count;
                const resolved = try self.expression(&value.expression);
                try columns.append(self.arena, .{
                    .expression = resolved,
                    .name = value.alias,
                    .has_aggregate = self.has_aggregate,
                    .part_count = self.part_count - parts_before,
                });
            },
            .all, .all_of => {
                const table = self.table orelse return if (column.* == .all) error.MissingTable else error.UnknownTable;
                if (column.* == .all_of and !eqlName(column.all_of, self.table_name)) return error.UnknownTable;
                if (table.definition.columns.len > max_columns - columns.items.len) return error.TooManyColumns;
                for (table.definition.columns, 0..) |source, i| try columns.append(self.arena, .{
                    .expression = .{ .name = referenceTo(table.definition, i) },
                    .name = source.name,
                    .has_aggregate = false,
                    .part_count = 1,
                });
            },
        };
        return columns.toOwnedSlice(self.arena);
    }

    const Term = struct {
        expression: Expression,
        /// The index of the column of the result that the name or number stands for. null if it is an expression.
        column: ?usize,
    };

    /// Resolves a term of `ORDER BY` or `GROUP BY`. It can be the number of a column of the result. In
    /// `ORDER BY` only, a name alone is first looked for in the result, and then in the table.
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
        return &column.expression;
    }

    /// Resolves a name inside an expression. Those of the table come first.
    fn nameValue(self: *Resolver, name: Name) Error!Expression {
        if (self.tableReference(name)) |reference| return .{ .name = reference };
        if (self.resultNamed(name)) |column| return .{ .name = .{ .alias = try self.valueOf(&self.columns[column]) } };
        if (name.table == null and name.column.quote == .none) {
            for ([_]bool{ true, false }) |value| {
                if (eqlName(name.column.text, if (value) "true" else "false")) return .{ .name = .{ .boolean = value } };
            }
        }
        return error.UnknownColumn;
    }

    fn tableReference(self: *const Resolver, name: Name) ?Reference {
        const table = self.table orelse return null;
        if (name.table) |part| if (!eqlName(part.text, self.table_name)) return null;
        if (name.schema) |part| if (!eqlName(part.text, main_schema)) return null;
        const definition = table.definition;
        for (definition.columns, 0..) |column, i| if (eqlName(column.name, name.column.text)) return referenceTo(definition, i);
        // A column with one of these names hides only that name.
        const is_rowid = !definition.without_rowid and isAnyOf(name.column.text, &.{ "rowid", "oid", "_rowid_" });
        return if (is_rowid) .rowid else null;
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

fn referenceTo(definition: *const Definition, column: usize) Reference {
    return if (definition.rowid_alias == column) .rowid else .{ .column = column };
}

/// The value of a term of `ORDER BY` or `GROUP BY` that is a whole number, with any signs before it.
/// sqlite3 takes a number that does not fit in 32 bits as an ordinary constant, so this is null for it.
fn wholeNumber(arena: Allocator, written: *const Written) Allocator.Error!?i64 {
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

/// Checks the expressions of the resolved `source`, in the order of `Query`, with a `;` before each clause.
fn expectResolved(expected: []const u8, source: []const u8) !void {
    errdefer std.debug.print("source: {s}\n", .{source});
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const query = try resolveSource(arena.allocator(), source);
    var out: Io.Writer.Allocating = .init(arena.allocator());
    for (query.columns, 0..) |column, i| try out.writer.print("{s}{f}", .{ if (i == 0) "" else ", ", &column.expression });
    if (query.where) |*where| try out.writer.print("; where {f}", .{where});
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
    try expectRefused(error.Unsupported, &.{
        "SELECT 1 FROM t, u",                  "SELECT t.a FROM t JOIN u ON t.i = u.v", "SELECT 1 FROM t LEFT JOIN u USING (v)",
        "SELECT 1 FROM t NATURAL FULL JOIN u", "SELECT 1 FROM t JOIN (u JOIN w)",       "SELECT x.a FROM (t CROSS JOIN u) AS x",
    });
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
    try testing.expectEqualStrings("t", query.table.?.entry.name);
    try testing.expectEqualStrings("nocase", query.table.?.definition.columns[1].collation);
    try testing.expectEqualStrings("TA", query.table.?.index.only);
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
    for ([_][]const u8{ "SELECT SUM(i), sum(rowid) FROM t", "SELECT count(), count(*) FROM t", "SELECT a COLLATE X, A COLLATE x FROM t" }) |source| {
        const query = try resolveSource(arena.allocator(), source);
        try testing.expect(isSame(&query.columns[0].expression, &query.columns[1].expression));
    }
    const query = try resolveSource(arena.allocator(), "SELECT a AS z, max(a) FROM t ORDER BY max(z)");
    try testing.expect(isSame(&query.columns[1].expression, &query.order_by[0].expression));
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
    try testing.expectEqualDeep(Expression{ .name = .{ .column = 1 } }, next.*);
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
