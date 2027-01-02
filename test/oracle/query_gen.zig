//! Makes a database and `SELECT` statements on its tables from a seed number, for comparing `azito.Database.query` with the real sqlite3.
//!
//! Every statement has a form that azito answers. When azito gets a new form, add it here. sqlite3 refuses some of the statements, but only for
//! mistakes that azito reports too. There is at most one kind of mistake in a statement, because sqlite3 does not promise which one it reports.
//!
//! In a `WHERE`, nothing is refused for the values of a row. sqlite3 can skip a row with an index before it computes the other conditions, so
//! whether it refuses such a statement depends on how it searches. In the columns of the result, both compute the same rows.
//!
//! sqlite3 promises no order for rows that are equal in all terms of an `ORDER BY`, so each one ends with the primary key.
//!
//! With a `LIMIT` but no `ORDER BY`, the answer depends on the order of the rows. sqlite3 keeps the order of the table only if it uses neither an
//! index nor the rowid to search. So such a statement always has a `NOT INDEXED`, and a `+` before each condition.
//!
//! With both a `LIMIT` and an `ORDER BY`, nothing is refused for the values of a row. sqlite3 does not compute the columns of every row then, and
//! which ones it does depends on how it searches, and on whether the statement is alone or part of an `INSERT`.
//!
//! Rows that are the same for a `DISTINCT` can still look different, such as 1 and 1.0. sqlite3 gives the one that it reads first, so the table has to
//! be read in the same order. Such a statement has a `NOT INDEXED` and a `+` before each condition too, and sqlite3 cannot get the order of its
//! `ORDER BY` by reading a `WITHOUT ROWID` table from its end.
//!
//! Beside an aggregate function, the values of one row are given, and the sum of real numbers depends on their order. So such a statement has a
//! `NOT INDEXED` and a `+` before each condition too. For a `min` or `max`, sqlite3 can read a `WITHOUT ROWID` table from its end, unless there is a `+`
//! before the argument.
//!
//! The same goes for a `GROUP BY`. sqlite3 can get the groups from a `WITHOUT ROWID` table in the order of its primary key, or its reverse, so there
//! each name in a `GROUP BY` has a `+` before it. An `ORDER BY` ends with the terms of the `GROUP BY`, because no two groups are equal in all of them.
//!
//! If several rows have the result of a `min` or `max`, sqlite3 promises only that the values come from one of them. `open_row.zig` tells when that
//! matters. But whether a statement is refused may not depend on it. So if something is refused for the values of a row, it is inside an aggregate
//! function or a term of the `GROUP BY`, which are computed for every row, or what is around it has no column outside of these functions.
//!
//! Some statements have one more condition, which lets only one rowid, some, or a range of them through.
//!
//! The statements on two or three tables are made on their own, by `generateJoins`. Their tables are small, because the number of rows grows with each
//! table. sqlite3 chooses which table it reads first. Where the answer depends on the order of the rows, as in the cases above, the statement has only
//! `CROSS JOIN`s and outer joins, which sqlite3 keeps in the order in which they are written, besides the `NOT INDEXED` and the `+` before each
//! condition. But sqlite3 takes an outer join for an ordinary one if another condition leaves out its rows of NULLs. So beside an outer join, such
//! a statement has an `IS TRUE` after each of the other conditions, which sqlite3 does not look into.
//!
//! If there is a `RIGHT` or `FULL JOIN`, no `ON` can use a table that comes later, and a column that is shared with a third table has to be shared by
//! the first two already. A few statements break the second rule, and are refused.
//!
//! The statements whose conditions sqlite3 and azito can use an index for are made on their own too, by `generateIndexed`. Their tables have rowids, a
//! `UNIQUE` constraint or index, other indexes, and only a few different values, so that many rows have the same ones. The order of the rows does not matter in
//! these, or an `ORDER BY` leaves only one. `generateRanges` makes such statements with a `<`, `<=`, `>`, `>=`, or `BETWEEN` in each of them.
//! `generateKeyed` makes both kinds for `WITHOUT ROWID` tables, and their conditions can be about the primary key too. Some of all these have an `ORDER BY`
//! that starts with the terms of an index, or with the reverse of them.
//!
//! `generateIndexedJoins` joins two or three such tables, of both kinds. Each join has a condition that compares a column of an index with a value of a table before, or if they are
//! written the other way round, of a table after it.
//!
//! `generateCompounds` combines two to five `SELECT`s on small tables with `UNION ALL`, `UNION`, `INTERSECT`, and `EXCEPT`. sqlite3 promises nothing about which one of several equal
//! values it gives, so these answers are compared without what `Query.is_combined` tells. An `ORDER BY` of such a statement ends with every column of the result, each with the collation that
//! decides which rows are the same. If rows are left out because they are the same as others, a term with a collation of its own leaves the order open, because that can depend on which one is given.
//! Then there is no `LIMIT`.
//!
//! `generateSubqueries` makes statements with a `SELECT` in the `FROM`, which can have others in its own. Each one reads one to three tables or `SELECT`s, and can have a `DISTINCT`, groups, conditions, an order with a
//! `LIMIT`, or operators. They are compared without the order of the rows, and like the combined ones without the differences between equal values. But a column that takes one value for several equal ones, as with a
//! `DISTINCT`, could give different answers in an expression. So outside of its `SELECT`, it is only given, compared with a constant, or grouped. `SubqueryColumn.is_open` marks it. A `LIMIT` comes after an order by all columns.
//! Only a column of the result is ever refused for the values of a row, and only in a `SELECT` on one table, without a join outside of it. Anywhere else, it depends on the order of the tables and the conditions whether it is computed.
//!
//! sqlite3 does not look up the collation of a comparison that it uses to look for a rowid, as in `rowid BETWEEN 1 COLLATE nope AND 5`. So a
//! condition with a collation that does not exist has a `+` before it. It also leaves out a `LEFT JOIN` whose table is not used and adds no rows,
//! together with the mistakes in its `ON`, and it can take a `FULL JOIN` for a `LEFT JOIN`. So if there is a mistake in the `ON` of an outer join, a
//! column of its table is in the result.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;
const azito = @import("azito");
const Expressions = @import("evaluate_tests.zig").Generator;
const Value = azito.record.Value;
const writeValue = @import("compare_tests.zig").writeValue;

/// How many statements each seed has.
pub const query_count = 60;

/// How many statements with conditions on indexed columns each seed has.
pub const indexed_count = 60;

/// How many statements with ranges of indexed columns each seed has.
pub const range_count = 60;

/// How many statements with conditions on the primary key or an index of a `WITHOUT ROWID` table each seed has.
pub const keyed_count = 60;

/// How many statements that join tables by indexed columns each seed has.
pub const indexed_join_count = 30;

/// How many statements on several tables each seed has.
pub const join_count = 60;

/// How many statements that combine several `SELECT`s each seed has.
pub const compound_count = 60;

/// How many statements with `SELECT`s in a `FROM` each seed has.
pub const subquery_count = 60;

pub const Query = struct {
    /// Has no `;` at the end.
    sql: []const u8,
    /// How many values each row has, if sqlite3 does not refuse the statement.
    column_count: usize,
    has_limit: bool = false,
    /// Whether the statement has an `ORDER BY` that leaves only one possible order.
    is_ordered: bool = false,
    is_distinct: bool = false,
    /// Whether the statement has aggregate functions where there can be some, but no `GROUP BY`, so that it gives one row at most.
    has_aggregate: bool = false,
    is_grouped: bool = false,
    /// What comes after the `HAVING`, if there is one.
    having: ?[]const u8 = null,
    /// Whether it has one where there can be none, or one with the wrong number of arguments.
    is_misused: bool = false,
    /// The condition that sqlite3 can use to look for the rows by their rowids.
    rowid_condition: ?[]const u8 = null,
    /// How many tables it joins.
    table_count: usize = 1,
    /// Whether azito reads the tables in the order in which they are written, as it does beside a `CROSS` or `LEFT JOIN`.
    keeps_table_order: bool = true,
    /// If it does not, the same statement with a `CROSS JOIN` in every order of the tables.
    in_every_order: []const []const u8 = &.{},
    has_left_join: bool = false,
    /// Whether there is a `RIGHT` or `FULL JOIN` in it.
    has_right_join: bool = false,
    /// Whether there is a `USING` or a `NATURAL JOIN` in it.
    has_shared_columns: bool = false,
    /// The same statement with a `NOT INDEXED`, if it was made for using an index. For a `WITHOUT ROWID` table, its conditions are also below an `OR`, because
    /// the primary key is used in spite of a `NOT INDEXED`.
    without_index: ?[]const u8 = null,
    /// Whether it combines several `SELECT`s. Then two values that some collation takes for the same one, or 1 and 1.0, count as no difference.
    is_combined: bool = false,
};

pub const Script = struct {
    /// The statements that fill an empty database.
    setup: []const u8,
    queries: []const Query,
};

/// The same `seed` always gives the same result, which `arena` owns.
pub fn generate(arena: Allocator, seed: u64) !Script {
    var prng: std.Random.DefaultPrng = .init(seed);
    var builder: Builder = .{
        .arena = arena,
        .random = prng.random(),
        .expressions = .{ .arena = arena, .random = prng.random() },
    };
    var setup: Io.Writer.Allocating = .init(arena);
    try setup.writer.print("PRAGMA page_size = {s};\nBEGIN;\n", .{builder.pick(&.{ "512", "1024", "4096" })});
    const tables = try arena.alloc(Table, 1 + builder.below(3));
    for (tables, 1..) |*table, number| table.* = try builder.table(&setup.writer, number);
    try setup.writer.writeAll("COMMIT;\n");

    const queries = try arena.alloc(Query, query_count);
    for (queries) |*query| query.* = try builder.query(tables);
    return .{ .setup = setup.written(), .queries = queries };
}

/// Like `generate`, but all statements join two or three tables.
pub fn generateJoins(arena: Allocator, seed: u64) !Script {
    var prng: std.Random.DefaultPrng = .init(seed);
    var builder: Builder = .{
        .arena = arena,
        .random = prng.random(),
        .expressions = .{ .arena = arena, .random = prng.random() },
        .max_rows = 8,
        // So that the keys of two tables are often the same.
        .max_rowid = 12,
    };
    var setup: Io.Writer.Allocating = .init(arena);
    try setup.writer.writeAll("BEGIN;\n");
    var tables: [3]Table = undefined;
    for (&tables, 1..) |*table, number| table.* = try builder.table(&setup.writer, number);
    try setup.writer.writeAll("COMMIT;\n");

    const queries = try arena.alloc(Query, join_count);
    for (queries) |*query| query.* = try builder.join(&tables);
    return .{ .setup = setup.written(), .queries = queries };
}

/// Like `generate`, but each statement combines several `SELECT`s.
pub fn generateCompounds(arena: Allocator, seed: u64) !Script {
    var prng: std.Random.DefaultPrng = .init(seed);
    var builder: Builder = .{
        .arena = arena,
        .random = prng.random(),
        .expressions = .{ .arena = arena, .random = prng.random() },
        .max_rows = 10,
        // So that two tables often have the same rowids.
        .max_rowid = 12,
    };
    var setup: Io.Writer.Allocating = .init(arena);
    try setup.writer.writeAll("BEGIN;\n");
    var tables: [3]Table = undefined;
    for (&tables, 1..) |*table, number| table.* = try builder.table(&setup.writer, number);
    try setup.writer.writeAll("COMMIT;\n");

    const queries = try arena.alloc(Query, compound_count);
    for (queries) |*query| query.* = try builder.compound(&tables);
    return .{ .setup = setup.written(), .queries = queries };
}

/// Like `generate`, but each statement has a `SELECT` in its `FROM`.
pub fn generateSubqueries(arena: Allocator, seed: u64) !Script {
    var prng: std.Random.DefaultPrng = .init(seed);
    var builder: Builder = .{
        .arena = arena,
        .random = prng.random(),
        .expressions = .{ .arena = arena, .random = prng.random() },
    };
    var setup: Io.Writer.Allocating = .init(arena);
    const out = &setup.writer;
    try out.writeAll(
        \\BEGIN;
        \\CREATE TABLE t1(id INTEGER PRIMARY KEY, n INT, s TEXT, c TEXT COLLATE nocase, r REAL, v);
        \\CREATE TABLE t2(id INTEGER PRIMARY KEY, n INT, s TEXT);
        \\CREATE TABLE t3(n INT, s TEXT, v, PRIMARY KEY(s, n)) WITHOUT ROWID;
        \\
    );
    if (builder.chance(2, 3)) try out.writeAll("CREATE INDEX t1_n ON t1(n);\nCREATE INDEX t2_s ON t2(s, n);\n");
    for (Subqueries.tables) |table_of_rows| for (0..2 + builder.below(5)) |_| {
        try out.print("INSERT OR IGNORE INTO {s} VALUES (", .{table_of_rows.name});
        for (table_of_rows.columns, 0..) |column, i| {
            const is_key = table_of_rows.columns.len == 3 and std.mem.eql(u8, table_of_rows.name, "t3") and i < 2;
            const value = if (std.mem.eql(u8, column, "id")) try builder.format("{d}", .{1 + builder.below(9)}) else if (is_key) builder.pick(&.{ "1", "2", "'a'", "'B'" }) else builder.pick(&Subqueries.constants);
            try out.print("{s}{s}", .{ if (i == 0) "" else ", ", value });
        }
        try out.writeAll(");\n");
    };
    try out.writeAll("COMMIT;\n");
    const queries = try arena.alloc(Query, subquery_count);
    for (queries) |*query| {
        var maker: Subqueries = .{ .builder = &builder };
        query.* = try maker.query();
    }
    return .{ .setup = setup.written(), .queries = queries };
}

/// Like `generate`, but the conditions of all statements are about columns that have an index.
pub fn generateIndexed(arena: Allocator, seed: u64) !Script {
    return generateForIndexes(arena, seed, indexed_count, .rowid, .equalities);
}

/// Like `generateIndexed`, but each statement limits a column to a range, after columns with other conditions if it is not the first one of its index.
pub fn generateRanges(arena: Allocator, seed: u64) !Script {
    return generateForIndexes(arena, seed, range_count, .rowid, .ranges);
}

/// Like `generateIndexed` and `generateRanges`, but the tables are `WITHOUT ROWID`, and the conditions are about their primary keys or about an index.
pub fn generateKeyed(arena: Allocator, seed: u64) !Script {
    return generateForIndexes(arena, seed, keyed_count, .primary_key, .both);
}

/// Like `generateIndexed`, but the statements join two or three tables, which can be `WITHOUT ROWID`.
pub fn generateIndexedJoins(arena: Allocator, seed: u64) !Script {
    var prng: std.Random.DefaultPrng = .init(seed);
    var builder: Builder = .{
        .arena = arena,
        .random = prng.random(),
        .expressions = .{ .arena = arena, .random = prng.random() },
        // Without an index, each row of one table is compared with each of another one.
        .more_indexed_rows = 10,
    };
    var setup: Io.Writer.Allocating = .init(arena);
    try setup.writer.writeAll("PRAGMA page_size = 512;\nBEGIN;\n");
    var tables: [3]IndexedTable = undefined;
    for (&tables, 1..) |*table, number| table.* = try builder.indexedTable(&setup.writer, number, if (builder.chance(1, 3)) .primary_key else .rowid);
    try setup.writer.writeAll("COMMIT;\n");

    const queries = try arena.alloc(Query, indexed_join_count);
    for (queries) |*query| query.* = try builder.indexedJoin(&tables);
    return .{ .setup = setup.written(), .queries = queries };
}

/// What a table is stored by.
const StoredBy = enum { rowid, primary_key };

fn generateForIndexes(arena: Allocator, seed: u64, count: usize, stored_by: StoredBy, kind: enum { equalities, ranges, both }) !Script {
    var prng: std.Random.DefaultPrng = .init(seed);
    var builder: Builder = .{
        .arena = arena,
        .random = prng.random(),
        .expressions = .{ .arena = arena, .random = prng.random() },
    };
    var setup: Io.Writer.Allocating = .init(arena);
    try setup.writer.writeAll("PRAGMA page_size = 512;\nBEGIN;\n");
    var tables: [2]IndexedTable = undefined;
    for (&tables, 1..) |*table, number| table.* = try builder.indexedTable(&setup.writer, number, stored_by);
    try setup.writer.writeAll("COMMIT;\n");

    const queries = try arena.alloc(Query, count);
    for (queries) |*query| query.* = try builder.indexedQuery(&tables[builder.below(tables.len)], switch (kind) {
        .equalities => false,
        .ranges => true,
        .both => builder.chance(1, 2),
    });
    return .{ .setup = setup.written(), .queries = queries };
}

/// Its last column is `pad`, which makes the rows long and is in no index.
const IndexedTable = struct {
    name: []const u8,
    /// Without `pad`.
    columns: []const []const u8,
    keys: []const Key,
    /// The columns of the primary key if the table is `WITHOUT ROWID`. Then `keys` has them too.
    primary_key: ?[]const []const u8,
    literals: []const []const u8,

    /// What an index is sorted by.
    const Key = struct {
        /// In order.
        columns: []const []const u8,
        /// The terms of an `ORDER BY` in the order of the items, and in the reverse of it.
        terms: [2][]const u8,
    };
};

const Table = struct {
    name: []const u8,
    /// As they are written in SQL, with their quotes.
    columns: []const []const u8,
    has_rowid: bool,
    /// The primary key, or the rowid. No two rows have the same values in these.
    key: []const []const u8,
    /// Some of the values that were put in, as literals. Conditions compare with them, so that they are true for some rows.
    literals: []const []const u8,
};

/// Every table has these, because the mistakes that `Expressions` makes use them.
const required_columns = [_][]const u8{ "k", "a", "b" };
const other_columns = [_][]const u8{ "c", "D", "\"group\"", "\"two words\"", "[列]", "\"q\"\"q\"" };
const types = [_][]const u8{ "INT", "TEXT", "", "REAL", "NUMERIC", "BLOB", "VARCHAR(9)" };
const collations = [_][]const u8{ "", "", "", " COLLATE nocase", " COLLATE rtrim" };
/// Only literals. azito does not know the value of another default for the rows that do not have the column.
const defaults = [_][]const u8{ "NULL", "0", "-7", "1.5", "'1'", "'Abc '", "''", "x'31'", "9223372036854775807" };
const comparisons = [_][]const u8{ " = ", " = ", " == ", " <> ", " != ", " < ", " <= ", " > ", " >= ", " IS ", " IS NOT " };
const patterns = [_][]const u8{ "'a%'", "'A%'", "'%c'", "'1%'", "'_'", "'%'", "''", "'é%'", "'abc'" };
const globs = [_][]const u8{ "'a*'", "'A*'", "'*c'", "'1*'", "'?'", "'*'", "'[a-c]*'", "'abc'" };
/// Values for `LIMIT` that sqlite3 takes as an integer.
const limits = [_][]const u8{ "1", "2", "3", "5", "10", "0", "-1", "'2'", "4.0", "' 3 '", "'1e0'", "1 + 1", "1 || 0", "CAST('2x' AS INT)", "true", "9223372036854775807", "-9223372036854775808" };
const offsets = [_][]const u8{ "0", "1", "2", "4", "7", "-5", "'1'", "2.0", "3 - 1", "false", "-0.0", "+'3'", "9223372036854775807" };
/// sqlite3 refuses these when it computes them.
const bad_limits = [_][]const u8{ "1.5", "NULL", "'x'", "''", "x'31'", "'2x'", "9e999", "1 / 0", "9223372036854775808" };
/// What the rowid is compared with, besides the numbers of rows that can be there.
const rowid_values = [_][]const u8{
    "NULL",  "'5'",  "' 7.0 '", "3.0", "4.5",                 "-0.5",                 "'x'",                 "'8x'",   "''",    "x'31'",  "x''",
    "2 + 9", "true", "-1",      "0",   "9223372036854775807", "-9223372036854775808", "9223372036854775808", "-9e999", "9e999", "'2'||1",
};
const order_collations = [_][]const u8{ "", "", "", " COLLATE nocase", " COLLATE RTRIM", " COLLATE binary" };
const directions = [_][]const u8{ "", "", " ASC", " DESC", " DESC", " NULLS FIRST", " NULLS LAST", " ASC NULLS LAST", " DESC NULLS FIRST", " DESC NULLS LAST" };
/// sqlite3 refuses these, wherever they are in an `ORDER BY`.
const bad_terms = [_][]const u8{ "0", "99", "-1", "+(99)", "nope", "nope(1)", "1 COLLATE nope", "k COLLATE nope" };
const aggregate_names = [_][]const u8{ "count", "count", "sum", "sum", "total", "avg", "min", "min", "max", "MAX", "group_concat", "Group_Concat" };
/// What `group_concat` can have as its second argument, besides a column.
const separators = [_][]const u8{ "'-'", "', '", "''", "','", "NULL", "1.5", "x'2f'", "'é' COLLATE nocase" };
/// sqlite3 refuses these in the result.
const misused_calls = [_][]const u8{ "sum(count(*))", "max(abs(min(k)))", "count(1 + sum(a))", "max()", "min(*)", "sum()", "avg(a, b)", "total(*)", "count(a, b)", "sum(DISTINCT a, b)", "count(DISTINCT)", "group_concat(DISTINCT a, b)", "group_concat(DISTINCT k, '-')", "group_concat()", "group_concat(a, b, k)", "group_concat(a, max(b))" };
/// sqlite3 refuses these in the conditions, even beside a result with an aggregate function.
const misused_conditions = [_][]const u8{ "count(*) > 0", "k = max(k)", "sum(a) IS NULL", "abs(total(b))", "avg()", "NOT count(DISTINCT a)", "group_concat(a, b) = '1'", "count(DISTINCT)" };
/// These go into the tables besides the cells that `Expressions` makes.
const more_cells = [_]Value{
    .{ .text = "é" },
    .{ .text = "列 it's" },
    .{ .text = "😀abc" },
    .{ .blob = "\x00\xff" },
    .{ .blob = "\xe5\x88\x97" },
    .{ .integer = 200 },
    .{ .integer = -70000 },
    .{ .real = 0x1.8p-1074 },
    .{ .real = 123456.789 },
    // Needs overflow pages if the pages are small.
    .{ .text = "abc" ++ @as([700]u8, @splat('~')) },
    .{ .blob = "ABC" ++ @as([1500]u8, @splat('~')) },
};

/// sqlite3 refuses these in a column or a condition of a join whose first two tables are `x` and `y`.
const bad_join_parts = [_][]const u8{
    "k",          "a = 1",     "x.nope", "q.a", "main.q.a", "nope(1)", "abs(nope(x.a))", "length()", "coalesce(y.b)", "x.a = 'a' COLLATE nope", "y.k COLLATE nope = x.k", "0x10000000000000000",
    "x.b = nope", "y.\"b c\"",
};
/// What `Expressions.overflows` and `Expressions.bad_escapes` are, but with names that only one table has.
const join_overflows = [_][]const u8{ "abs(-9223372036854775808)", "abs(-9223372036854775808 + 0 * length(x.k))", "abs(-9223372036854775808 + 0 * coalesce(length(y.a), 1))" };
const join_bad_escapes = [_][]const u8{ "'a' LIKE 'a' ESCAPE 'ab'", "x.a LIKE y.b ESCAPE ''" };
/// These are for what is computed once for each group. With only constants, sqlite3 would compute them before the first row, or for each row.
const group_overflows = [_][]const u8{"abs(-9223372036854775808 + 0 * count(*))"};
const group_bad_escapes = [_][]const u8{"'a' LIKE 'a' ESCAPE ('ab' || count(*))"};
/// sqlite3 refuses these in a `USING`.
const bad_shared_columns = [_][]const u8{ "nope", "k, nope", "rowid", "nope, a" };

/// The one kind of mistake that a statement can have.
const Mistake = union(enum) {
    /// None, or one in an expression.
    expression: Expressions.Trouble,
    unknown_column,
    unknown_table,
    /// The value of the `LIMIT` or `OFFSET` is not an integer.
    limit,
    /// A term of the `ORDER BY` is one of `bad_terms`.
    order,
};

const Builder = struct {
    arena: Allocator,
    random: std.Random,
    expressions: Expressions,
    /// The most rows of a table.
    max_rows: usize = 30,
    /// Most rowids are not larger.
    max_rowid: i64 = 40,
    /// How much the number of rows that `indexedRows` tries to add can differ.
    more_indexed_rows: usize = 60,

    /// Writes the SQL that makes one table with its rows and indexes.
    fn table(self: *Builder, out: *Io.Writer, number: usize) !Table {
        const name = try self.format("t{d}", .{number});
        const columns = try self.arena.alloc([]const u8, required_columns.len + self.below(4));
        const first_other = self.below(other_columns.len);
        for (columns, 0..) |*column, i| {
            column.* = if (i < required_columns.len) required_columns[i] else other_columns[(first_other + i) % other_columns.len];
        }
        self.random.shuffleWithIndex([]const u8, columns, u32);

        const Key = enum { none, integer, without_rowid };
        const key = self.random.enumValue(Key);
        // The last columns can be added when there are rows already. A column of the primary key cannot.
        var created = columns.len;
        while (created > 1 and !std.mem.eql(u8, columns[created - 1], "k") and self.chance(1, 3)) created -= 1;
        try out.print("CREATE TABLE {s}(", .{name});
        for (columns[0..created], 0..) |column, i| {
            if (i > 0) try out.writeAll(", ");
            const is_alias = key == .integer and std.mem.eql(u8, column, "k");
            if (is_alias) try out.writeAll("k INTEGER PRIMARY KEY") else try out.print("{s} {s}{s}", .{ column, self.pick(&types), self.pick(&collations) });
        }
        var key_columns: []const []const u8 = &.{"rowid"};
        if (key == .without_rowid) {
            const other = columns[self.below(created)];
            const has_two = !std.mem.eql(u8, other, "k") and self.chance(1, 2);
            try out.print(", PRIMARY KEY({s}{s}k{s})", .{ if (has_two) other else "", if (has_two) ", " else "", self.pick(&.{ "", " DESC" }) });
            key_columns = try self.arena.dupe([]const u8, if (has_two) &.{ other, "k" } else &.{"k"});
        }
        try out.print("){s};\n", .{if (key == .without_rowid) " WITHOUT ROWID" else ""});

        var literals: std.ArrayList([]const u8) = .empty;
        try literals.append(self.arena, "1");
        const row_count = if (self.chance(1, 10)) 0 else 1 + self.below(self.max_rows);
        for (0..row_count + 1) |n| {
            // The columns are added after some of the rows, or after all of them.
            const is_last = n == row_count;
            while (created < columns.len and (is_last or self.chance(1, 8))) : (created += 1) {
                try out.print("ALTER TABLE {s} ADD COLUMN {s} {s}{s} DEFAULT {s};\n", .{ name, columns[created], self.pick(&types), self.pick(&collations), self.pick(&defaults) });
            }
            if (is_last) break;
            // Leaves out a row whose key is NULL or was there before.
            try out.print("INSERT OR IGNORE INTO {s} VALUES (", .{name});
            for (columns[0..created], 0..) |column, i| {
                if (i > 0) try out.writeAll(", ");
                const value: Value = if (key == .integer and std.mem.eql(u8, column, "k")) self.rowid() else self.cell();
                try writeValue(out, value);
                if (self.chance(1, 4)) try literals.append(self.arena, try self.literal(value));
            }
            try out.writeAll(");\n");
        }

        for (0..self.below(4)) |i| {
            try out.print("CREATE INDEX {s}_{d} ON {s}(", .{ name, i, name });
            for (0..1 + self.below(3)) |j| {
                if (j > 0) try out.writeAll(", ");
                const column = self.pick(columns);
                if (self.chance(1, 8)) try out.print("length({s})", .{column}) else try out.print("{s}{s}", .{ column, self.pick(&collations) });
                try out.writeAll(self.pick(&.{ "", "", " DESC" }));
            }
            try out.writeAll(")");
            if (self.chance(1, 5)) try out.print(" WHERE {s}{s}", .{ self.pick(columns), self.pick(&.{ " IS NOT NULL", " > 0", " = 'abc'" }) });
            try out.writeAll(";\n");
        }
        return .{ .name = name, .columns = columns, .has_rowid = key != .without_rowid, .key = key_columns, .literals = literals.items };
    }

    fn cell(self: *Builder) Value {
        return if (self.chance(1, 6)) more_cells[self.below(more_cells.len)] else self.expressions.cell();
    }

    fn rowid(self: *Builder) Value {
        const edges = [_]i64{ std.math.minInt(i64), -1, 0, 9007199254740993, std.math.maxInt(i64) };
        return .{ .integer = if (self.chance(1, 8)) edges[self.below(edges.len)] else self.random.intRangeAtMost(i64, 1, self.max_rowid) };
    }

    /// Writes `value` in a way that azito can read, unlike `writeValue`.
    fn literal(self: *Builder, value: Value) ![]const u8 {
        return switch (value) {
            .null => "NULL",
            .integer => |integer| self.format("{d}", .{integer}),
            .real => |real| if (std.math.isInf(real)) "9e999" else self.format("{e}", .{real}),
            .text => |bytes| self.format("'{s}'", .{try std.mem.replaceOwned(u8, self.arena, bytes, "'", "''")}),
            .blob => |bytes| self.format("x'{x}'", .{bytes}),
        };
    }

    fn query(self: *Builder, tables: []const Table) !Query {
        if (self.chance(1, 12)) return self.queryWithoutTable();
        const from = &tables[self.below(tables.len)];
        if (self.chance(1, 10)) return self.queryOfAlias(from);
        if (self.chance(1, 5)) return self.queryOfAllRows(from);
        if (self.chance(1, 4)) return self.queryOfGroups(from);
        const mistake: Mistake = if (self.chance(3, 4)) .{ .expression = .none } else switch (self.below(10)) {
            0 => .unknown_column,
            1 => .unknown_table,
            2, 3, 4 => .{ .expression = .computed },
            5 => .limit,
            6 => .order,
            else => .{ .expression = self.random.enumValue(Expressions.Trouble) },
        };

        const has_limit = mistake == .limit or self.chance(1, 3);
        const can_fail_later = mistake == .expression and mistake.expression == .computed;
        const is_ordered = mistake == .order or (self.chance(1, 2) and !(has_limit and can_fail_later));
        const is_distinct = self.chance(1, 3);
        const is_pinned = is_distinct or (has_limit and !is_ordered);

        // The table can have another name in the statement, and then the first one is not known.
        const alias: ?[]const u8 = if (self.chance(1, 3)) self.pick(&.{ "x", "\"an alias\"" }) else null;
        const name = alias orelse from.name;
        var names: std.ArrayList([]const u8) = .empty;
        for (from.columns) |column| {
            try names.append(self.arena, column);
            if (self.chance(1, 4)) try names.append(self.arena, try self.format("{s}.{s}", .{ name, column }));
        }
        if (from.has_rowid) try names.append(self.arena, self.pick(&.{ "rowid", "oid", "_ROWID_" }));

        self.expressions.columns = names.items;
        self.expressions.trouble = if (mistake == .expression) mistake.expression else .none;
        // With an index, sqlite3 can come to another row first. So all rows must be refused for the same reason.
        const has_overflows = self.chance(1, 2);
        self.expressions.failures = if (has_overflows) &Expressions.overflows else &Expressions.bad_escapes;
        self.expressions.can_fail = self.expressions.trouble == .computed and has_overflows;

        var sql: Io.Writer.Allocating = .init(self.arena);
        const out = &sql.writer;
        try out.writeAll(if (is_distinct) "SELECT DISTINCT " else "SELECT ");
        var column_count: usize = 0;
        // The names of columns of the result. A condition can use them too.
        var aliases: std.ArrayList([]const u8) = .empty;
        // With many columns, two rows are hardly ever the same.
        for (0..1 + self.below(if (is_distinct) 2 else 4)) |i| {
            if (i > 0) try out.writeAll(", ");
            column_count += 1;
            switch (self.below(10)) {
                0 => {
                    try out.writeAll("*");
                    column_count += from.columns.len - 1;
                },
                1 => {
                    try out.print("{s}.*", .{name});
                    column_count += from.columns.len - 1;
                },
                2...4 => try out.writeAll(self.pick(names.items)),
                5...6 => {
                    const given = try self.format("z{d}", .{i});
                    // What is around the alias does not see a `COLLATE` in there. Above a constant that is refused, it would be computed early.
                    const collation = if (self.expressions.trouble == .computed) "" else self.pick(&order_collations);
                    try out.print("({s}){s} AS {s}", .{ try self.expressions.source(), collation, given });
                    try aliases.append(self.arena, given);
                },
                else => try out.writeAll(try self.expressions.source()),
            }
        }
        const in_condition = self.chance(1, 2);
        if (mistake == .unknown_column and !in_condition) {
            try out.writeAll(", nope");
            column_count += 1;
        }

        try out.print(" FROM {s}{s}", .{ self.pick(&.{ "", "", "main." }), if (mistake == .unknown_table) "nope" else from.name });
        if (alias) |given| try out.print(" AS {s}", .{given});
        if (is_pinned or self.chance(1, 8)) try out.writeAll(" NOT INDEXED");

        // From here on, nothing is refused for the values of a row.
        if (self.expressions.trouble == .computed) {
            self.expressions.trouble = .none;
            self.expressions.can_fail = false;
        } else {
            try names.appendSlice(self.arena, aliases.items);
            self.expressions.columns = names.items;
        }
        const rowid_condition: ?[]const u8 = if (from.has_rowid and self.chance(1, 2)) try self.rowidCondition() else null;
        // With many conditions, hardly any row is left.
        const condition_count = self.below(if (rowid_condition == null) 4 else 2);
        for (0..condition_count) |i| {
            try out.writeAll(if (i == 0) " WHERE " else " AND ");
            if (is_pinned) try out.writeAll("+(");
            try self.condition(out, names.items, from.literals);
            if (is_pinned) try out.writeAll(")");
        }
        if (rowid_condition) |text| {
            try out.writeAll(if (condition_count == 0) " WHERE " else " AND ");
            if (is_pinned) try out.print("+({s})", .{text}) else try out.writeAll(text);
        }
        if (mistake == .unknown_column and in_condition) try out.print(" {s} nope = 1", .{if (condition_count == 0 and rowid_condition == null) "WHERE" else "AND"});
        if (is_distinct and is_ordered and mistake != .order and self.chance(1, 3)) {
            // This leaves only one order too, because no two rows are the same.
            for (0..column_count) |i| try out.print("{s}{d}{s}", .{ if (i == 0) " ORDER BY " else ", ", i + 1, if (from.has_rowid and self.chance(1, 2)) self.pick(&directions) else "" });
        } else if (is_ordered) {
            const has_expressions = mistake == .expression and self.expressions.trouble == .none;
            try out.writeAll(" ORDER BY ");
            const count = self.below(4);
            const bad_place = if (mistake == .order) self.below(count + 1) else null;
            // No table is stored in this order, so sqlite3 has to sort the rows.
            if (is_distinct and (count > 0 or !from.has_rowid)) try out.print("typeof({s}){s}, ", .{ self.pick(from.columns), self.pick(&directions) });
            for (0..count + 1) |i| {
                if (i == bad_place) try out.print("{s}{s}, ", .{ self.pick(&bad_terms), self.pick(&directions) });
                if (i < count) try out.print("{s}{s}{s}, ", .{ try self.orderValue(names.items, column_count, has_expressions), self.pick(&order_collations), self.pick(&directions) });
            }
            for (from.key, 0..) |column, i| try out.print("{s}{s}{s}", .{ if (i == 0) "" else ", ", column, self.pick(&directions) });
        }
        if (has_limit) try self.limit(out, mistake == .limit);
        return .{ .sql = sql.written(), .column_count = column_count, .has_limit = has_limit, .is_ordered = is_ordered, .is_distinct = is_distinct, .rowid_condition = rowid_condition };
    }

    /// Writes the SQL that makes one table for `indexedQuery`.
    fn indexedTable(self: *Builder, out: *Io.Writer, number: usize, stored_by: StoredBy) !IndexedTable {
        const name = try self.format("t{d}", .{number});
        const columns: []const []const u8 = (&[_][]const u8{ "a", "b", "c", "d" })[0 .. 3 + self.below(2)];
        var keys: std.ArrayList(IndexedTable.Key) = .empty;
        try out.print("CREATE TABLE {s}({s}", .{ name, if (stored_by == .rowid) self.pick(&.{ "", "id INTEGER PRIMARY KEY, " }) else "" });
        for (columns) |column| {
            try out.print("{s} {s}{s}", .{ column, self.pick(&types), self.pick(&collations) });
            // Without rowids, a table with such a column would have few rows.
            if (stored_by == .rowid and self.chance(1, 8)) {
                try out.writeAll(" UNIQUE");
                try keys.append(self.arena, .{ .columns = try self.arena.dupe([]const u8, &.{column}), .terms = .{ column, try self.format("{s} DESC", .{column}) } });
            }
            try out.writeAll(", ");
        }
        try out.writeAll("pad");
        if (self.chance(1, 2)) {
            try out.writeAll(", UNIQUE(");
            try keys.append(self.arena, try self.indexedColumns(out, columns, 2));
            try out.writeAll(")");
        }
        var primary_key: ?[]const []const u8 = null;
        if (stored_by == .primary_key) {
            try out.writeAll(", PRIMARY KEY(");
            // With only a few columns, there are few rows, because no two can have the same values.
            const key = try self.indexedColumns(out, columns, if (self.chance(1, 5)) 1 else 3);
            primary_key = key.columns;
            try out.writeAll(")");
            // About half of the statements are about the primary key.
            try keys.appendNTimes(self.arena, key, 1 + keys.items.len + self.below(3));
        }
        try out.print("){s};\n", .{if (stored_by == .rowid) "" else " WITHOUT ROWID"});
        // Most of them come before all rows. A unique one leaves out a row whose values are there already.
        const late_index = self.below(6);
        // Most rows of a `WITHOUT ROWID` table are left out, because they have a NULL or the values of another one in the primary key.
        const tries: usize = if (stored_by == .rowid) 1 else 4;
        for (0..1 + self.below(4)) |i| {
            if (i == late_index) try self.indexedRows(out, name, columns, tries, null);
            // Rows that are there already can have the same values.
            const is_unique = i < late_index and self.chance(1, if (stored_by == .rowid) 3 else 8);
            try out.print("CREATE {s}INDEX {s}_{d} ON {s}(", .{ if (is_unique) "UNIQUE " else "", name, i, name });
            try keys.append(self.arena, try self.indexedColumns(out, columns, if (is_unique) 2 else 1));
            // azito may not use these.
            try out.writeAll(switch (self.below(12)) {
                0 => ") WHERE a IS NOT NULL",
                1 => ", length(b))",
                else => ")",
            });
            try out.writeAll(";\n");
        }
        var literals: std.ArrayList([]const u8) = .empty;
        try self.indexedRows(out, name, columns, tries, &literals);
        const number_of_row = if (stored_by == .rowid) "rowid" else "length(a || b)";
        if (self.chance(1, 2)) try out.print("DELETE FROM {s} WHERE {s} % 5 = 2;\n", .{ name, number_of_row });
        if (self.chance(1, 2)) try out.print("UPDATE OR IGNORE {s} SET {s} = {s} WHERE {s} % 7 = 3;\n", .{ name, self.pick(columns), self.pick(literals.items), number_of_row });
        return .{ .name = name, .columns = columns, .keys = keys.items, .primary_key = primary_key, .literals = literals.items };
    }

    /// Writes the terms of an index, and returns what it is sorted by.
    fn indexedColumns(self: *Builder, out: *Io.Writer, columns: []const []const u8, min_count: usize) !IndexedTable.Key {
        const key = try self.arena.alloc([]const u8, min_count + self.below(columns.len - min_count + 1));
        const first = self.below(columns.len);
        var terms: [2]Io.Writer.Allocating = @splat(.init(self.arena));
        for (key, 0..) |*column, i| {
            column.* = columns[(first + i) % columns.len];
            const before = if (i == 0) "" else ", ";
            const collation = if (self.chance(1, 6)) self.pick(&collations) else "";
            const direction = self.pick(&.{ "", "", " DESC" });
            try out.print("{s}{s}{s}{s}", .{ before, column.*, collation, direction });
            for (&terms, [_][]const u8{ direction, if (direction.len == 0) " DESC" else "" }) |*one, written| try one.writer.print("{s}{s}{s}{s}", .{ before, column.*, collation, written });
        }
        return .{ .columns = key, .terms = .{ terms[0].written(), terms[1].written() } };
    }

    /// Writes rows with only a few different values in each column. Adds these to `literals`. There are at least 20 rows for each of `tries`.
    fn indexedRows(self: *Builder, out: *Io.Writer, name: []const u8, columns: []const []const u8, tries: usize, literals: ?*std.ArrayList([]const u8)) !void {
        var pool: [7]Value = undefined;
        for (&pool) |*value| {
            value.* = self.cell();
            if (literals) |list| try list.append(self.arena, try self.literal(value.*));
        }
        for (0..tries * (20 + self.below(self.more_indexed_rows))) |_| {
            try out.print("INSERT OR IGNORE INTO {s}(", .{name});
            for (columns) |column| try out.print("{s}, ", .{column});
            try out.writeAll("pad) VALUES (");
            for (columns) |_| {
                try writeValue(out, if (self.chance(1, 10)) self.cell() else pool[self.below(pool.len)]);
                try out.writeAll(", ");
            }
            try out.writeAll("printf('%0200d', 1));\n");
        }
    }

    /// Makes a statement whose conditions are about the first columns of an index. If `has_range`, the last of these has one or two limits.
    fn indexedQuery(self: *Builder, from: *const IndexedTable, has_range: bool) !Query {
        self.expressions.columns = from.columns;
        self.expressions.trouble = .none;
        self.expressions.can_fail = false;
        var conditions: std.ArrayList([]const u8) = .empty;
        const index = from.keys[self.below(from.keys.len)];
        const key = index.columns;
        const used = key[0 .. 1 + self.below(key.len)];
        const settled = if (has_range) used[0 .. used.len - 1] else used;
        for (settled) |column| try conditions.append(self.arena, try self.indexedCondition(column, from.literals));
        if (has_range) for (0..1 + self.below(2)) |_| try conditions.append(self.arena, try self.rangeCondition(used[used.len - 1], from));
        while (self.chance(1, 3)) {
            var other: Io.Writer.Allocating = .init(self.arena);
            switch (self.below(4)) {
                0 => if (from.primary_key) |primary_key|
                    try other.writer.writeAll(try self.rangeCondition(self.pick(primary_key), from))
                else
                    try other.writer.print("rowid {s} {d}", .{ self.pick(&.{ ">", ">=", "<", "<=" }), self.below(70) }),
                1 => try other.writer.writeAll(try self.indexedCondition(self.pick(from.columns), from.literals)),
                else => try self.condition(&other.writer, from.columns, from.literals),
            }
            try conditions.append(self.arena, other.written());
        }
        self.random.shuffle([]const u8, conditions.items);
        const all_conditions = try std.mem.join(self.arena, " AND ", conditions.items);

        // An index can also give the rows in the order of an `ORDER BY`, with conditions or without them.
        const order = if (self.chance(1, 3)) index.terms[self.below(2)] else null;
        const where = if (order != null and !has_range and self.chance(1, 3)) "1" else all_conditions;
        if (from.primary_key) |primary_key| return self.keyedQuery(from, primary_key, key, where, order);
        const column = self.pick(from.columns);
        const kind: enum { rows, ordered, all_rows, groups } = if (order != null) .ordered else switch (self.below(8)) {
            0, 1, 2 => .rows,
            3, 4, 5 => .ordered,
            6 => .all_rows,
            else => .groups,
        };
        const result = switch (kind) {
            // An index can have all that is needed for the first of these.
            .rows, .ordered => if (self.chance(1, 3)) try self.format("rowid, {s}", .{try std.mem.join(self.arena, ", ", key)}) else self.pick(&.{ "rowid, *", "rowid, a, pad", "rowid, typeof(b), c", "rowid, a || b", "rowid" }),
            // Without other functions, the last two need only one row.
            .all_rows => self.pick(&.{ "count(*), min(rowid), max(rowid)", "count(a), count(DISTINCT typeof(b))", "max(rowid), a, b, pad", "min(rowid)", "max(rowid)" }),
            .groups => try self.format("typeof({s}), count(*), max(rowid)", .{column}),
        };
        var rest: Io.Writer.Allocating = .init(self.arena);
        var has_limit = false;
        switch (kind) {
            .rows, .all_rows => {},
            .ordered => {
                if (order) |terms| try rest.writer.print(" ORDER BY {s}, rowid{s}", .{ terms, self.pick(&directions) }) else if (self.chance(1, 3)) try rest.writer.print(" ORDER BY {s}{s}, rowid{s}", .{ column, self.pick(&directions), self.pick(&directions) }) else try rest.writer.print(" ORDER BY rowid{s}", .{self.pick(&directions)});
                has_limit = self.chance(1, 2);
                if (has_limit) try self.limit(&rest.writer, false);
            },
            .groups => try rest.writer.print(" GROUP BY typeof({s}) ORDER BY 1", .{column}),
        }
        const column_count: usize = if (std.mem.eql(u8, result, "rowid, *")) 0 else 1 + std.mem.count(u8, result, ",");
        const start = if (column_count == 0) try self.format("rowid, {s}, pad", .{try std.mem.join(self.arena, ", ", from.columns)}) else result;
        return .{
            .sql = try self.format("SELECT {s} FROM {s} WHERE {s}{s}", .{ start, from.name, where, rest.written() }),
            .without_index = try self.format("SELECT {s} FROM {s} NOT INDEXED WHERE {s}{s}", .{ start, from.name, where, rest.written() }),
            .column_count = if (column_count == 0) from.columns.len + 2 else column_count,
            .has_limit = has_limit,
            .is_ordered = kind == .ordered or kind == .groups,
            .has_aggregate = kind == .all_rows,
            .is_grouped = kind == .groups,
        };
    }

    /// Makes a statement with the condition `where` on a `WITHOUT ROWID` table. Nothing in it depends on the order of the rows, or on which of several equal
    /// values is given. `key` has the columns of an index, which can have all that is needed. If there are `terms`, they are the first ones of an `ORDER BY`.
    fn keyedQuery(self: *Builder, from: *const IndexedTable, primary_key: []const []const u8, key: []const []const u8, where: []const u8, terms: ?[]const u8) !Query {
        const column = self.pick(from.columns);
        const result, const rest: []const u8, const kind: enum { rows, ordered, all_rows, groups } = switch (if (terms != null) 3 else self.below(8)) {
            0, 1, 2 => .{ if (self.chance(1, 3)) try std.mem.join(self.arena, ", ", key) else self.pick(&.{ "*", "a, pad", "typeof(b), c", "a || b", "pad, a, b, c" }), "", .rows },
            3, 4, 5 => ordered: {
                var order: Io.Writer.Allocating = .init(self.arena);
                try order.writer.writeAll(" ORDER BY ");
                if (terms) |first| try order.writer.print("{s}, ", .{first}) else if (self.chance(1, 2)) try order.writer.print("{s}{s}, ", .{ column, self.pick(&directions) });
                // Two rows can have the same key with the collation of the column, if another one is written in the `PRIMARY KEY`.
                for (primary_key, 0..) |one, i| try order.writer.print("{s}{s} COLLATE binary{s}", .{ if (i == 0) "" else ", ", one, self.pick(&directions) });
                if (self.chance(1, 2)) try self.limit(&order.writer, false);
                break :ordered .{ self.pick(&.{ "*", "a, b, pad", "typeof(c), b" }), order.written(), .ordered };
            },
            6 => .{ self.pick(&.{ "count(*), count(a)", "count(b), count(DISTINCT typeof(b))", "max(length(pad)), min(length(a)), total(length(b))" }), "", .all_rows },
            else => .{ try self.format("typeof({s}), count(*)", .{column}), try self.format(" GROUP BY typeof({s}) ORDER BY 1", .{column}), .groups },
        };
        // sqlite3 and azito use the primary key in spite of it.
        const not_indexed = if (self.chance(1, 6)) " NOT INDEXED" else "";
        return .{
            .sql = try self.format("SELECT {s} FROM {s}{s} WHERE {s}{s}", .{ result, from.name, not_indexed, where, rest }),
            .without_index = try self.format("SELECT {s} FROM {s} NOT INDEXED WHERE (({s}) OR 0){s}", .{ result, from.name, where, rest }),
            .column_count = if (result[0] == '*') from.columns.len + 1 else 1 + std.mem.count(u8, result, ","),
            .has_limit = std.mem.find(u8, rest, " LIMIT ") != null,
            .is_ordered = kind == .ordered or kind == .groups,
            .has_aggregate = kind == .all_rows,
            .is_grouped = kind == .groups,
        };
    }

    /// Makes a statement that joins two or three of `tables`, and each one after the first by the first columns of one of its indexes. Nothing in it depends on the order of the rows, or on which
    /// of several equal values is given.
    fn indexedJoin(self: *Builder, tables: []const IndexedTable) !Query {
        self.expressions.trouble = .none;
        self.expressions.can_fail = false;
        const aliases = [_][]const u8{ "x", "y", "z" };
        const joined = try self.arena.alloc(IndexedTable, if (self.chance(1, 4)) 3 else 2);
        // All of the statement after the `SELECT`, for azito with and without indexes. Without rowids, a `NOT INDEXED` leaves the primary key.
        var with: Io.Writer.Allocating = .init(self.arena);
        var without: Io.Writer.Allocating = .init(self.arena);
        var where: [2]std.ArrayList([]const u8) = @splat(.empty);
        // How each table is joined, and its `ON` for both of them.
        const kinds = try self.arena.alloc([]const u8, joined.len);
        const ons = try self.arena.alloc([2]?[]const u8, joined.len);
        @memset(ons, @splat(null));
        var names: std.ArrayList([]const u8) = .empty;
        var keys: std.ArrayList([]const u8) = .empty;
        var order: std.ArrayList([]const u8) = .empty;
        var has_left_join = false;
        var keeps_table_order = false;
        for (joined, aliases[0..joined.len], 0..) |*one, alias, i| {
            const chosen = &tables[self.below(tables.len)];
            one.* = try self.qualified(chosen, alias);
            const earlier = names.items;
            try names.appendSlice(self.arena, one.columns);
            self.expressions.columns = names.items;

            var conditions: std.ArrayList([]const u8) = .empty;
            const key = one.keys[self.below(one.keys.len)].columns;
            try keys.appendSlice(self.arena, key);
            if (i == 0) {
                if (self.chance(1, 3)) try conditions.append(self.arena, try self.indexedCondition(key[0], one.literals));
            } else {
                const used = key[0 .. 1 + self.below(key.len)];
                // So that there are not too many rows, at least one column is compared with one of a table before.
                const first = self.below(used.len);
                for (used, 0..) |column, at| try conditions.append(self.arena, if (at == first or self.chance(1, 2))
                    try self.joinedCondition(column, earlier)
                else if (at == used.len - 1 and self.chance(1, 2))
                    try self.rangeCondition(column, one)
                else
                    try self.indexedCondition(column, one.literals));
            }
            while (self.chance(1, 4)) {
                var other: Io.Writer.Allocating = .init(self.arena);
                if (one.primary_key == null and self.chance(1, 3))
                    try other.writer.print("{s}.rowid {s} {d}", .{ alias, self.pick(&.{ ">", ">=", "<", "<=" }), self.below(40) })
                else
                    try self.condition(&other.writer, one.columns, one.literals);
                try conditions.append(self.arena, other.written());
            }
            self.random.shuffle([]const u8, conditions.items);

            const is_left = i > 0 and self.chance(1, 3);
            has_left_join = has_left_join or is_left;
            kinds[i] = if (i == 0) "" else if (is_left) " LEFT JOIN " else self.pick(&.{ " JOIN ", " CROSS JOIN " });
            keeps_table_order = keeps_table_order or is_left or std.mem.eql(u8, kinds[i], " CROSS JOIN ");
            if (conditions.items.len > 0) {
                const all = try std.mem.join(self.arena, " AND ", conditions.items);
                const hidden = if (one.primary_key == null) all else try self.format("(({s}) OR 0)", .{all});
                if (i > 0 and (is_left or self.chance(1, 2))) {
                    ons[i] = .{ all, hidden };
                } else for (&where, [_][]const u8{ all, hidden }) |*list, text| try list.append(self.arena, text);
            }
            // This says nothing about which rows match in a `LEFT JOIN`, but it can leave out the row of NULLs.
            if (is_left and self.chance(1, 3)) {
                const other = if (self.chance(1, 2)) try self.joinedCondition(self.pick(one.columns), earlier) else try self.indexedCondition(self.pick(one.columns), one.literals);
                const kept = if (self.chance(1, 2)) other else try self.format("({s} OR {s} IS NULL)", .{ other, self.pick(one.columns) });
                for (&where) |*list| try list.append(self.arena, kept);
            }
            if (one.primary_key) |primary_key| {
                for (primary_key) |column| try order.append(self.arena, try self.format("{s} COLLATE binary", .{column}));
            } else try order.append(self.arena, try self.format("{s}.rowid", .{alias}));
        }
        // Then each table is mostly found by a value of one that is written after it, and the last one is not found by a value of the others.
        const is_reversed = !keeps_table_order and self.chance(1, 2);
        for ([_]*Io.Writer.Allocating{ &with, &without }, &where, [_][]const u8{ "", " NOT INDEXED" }, 0..) |out, *list, hint, which| {
            for (0..joined.len) |at| {
                const i = if (is_reversed) joined.len - 1 - at else at;
                try out.writer.print("{s}{s} {s}{s}", .{ if (at == 0) "" else if (is_reversed) " JOIN " else kinds[i], joined[i].name, aliases[i], if (is_reversed and i == 0) " NOT INDEXED" else hint });
                const on = ons[i][which] orelse continue;
                if (at == 0) try list.append(self.arena, on) else try out.writer.print(" ON {s}", .{on});
            }
            if (list.items.len > 0) try out.writer.print(" WHERE {s}", .{try std.mem.join(self.arena, " AND ", list.items)});
        }

        var every_order: std.ArrayList([]const u8) = .empty;
        if (!keeps_table_order) {
            var all: std.ArrayList([]const u8) = .empty;
            try all.appendSlice(self.arena, where[0].items);
            // What is not in `where` yet.
            for (ons, 0..) |on, i| if (i != @as(usize, if (is_reversed) joined.len - 1 else 0)) {
                if (on[0]) |text| try all.append(self.arena, text);
            };
            for ([_][3]usize{ .{ 0, 1, 2 }, .{ 1, 0, 2 }, .{ 0, 2, 1 }, .{ 1, 2, 0 }, .{ 2, 0, 1 }, .{ 2, 1, 0 } }) |order_of_tables| {
                if (joined.len == 2 and order_of_tables[2] != 2) continue;
                var from: Io.Writer.Allocating = .init(self.arena);
                for (order_of_tables[0..joined.len], 0..) |i, at| {
                    try from.writer.print("{s}{s} {s}{s}", .{ if (at == 0) "" else " CROSS JOIN ", joined[i].name, aliases[i], if (is_reversed and i == 0) " NOT INDEXED" else "" });
                }
                try from.writer.print(" WHERE {s}", .{try std.mem.join(self.arena, " AND ", all.items)});
                try every_order.append(self.arena, from.written());
            }
        }

        const last = &joined[joined.len - 1];
        const kind: enum { rows, ordered, all_rows, groups } = switch (self.below(8)) {
            0, 1, 2 => .rows,
            3, 4, 5 => .ordered,
            6 => .all_rows,
            else => .groups,
        };
        const column = self.pick(names.items);
        const result = switch (kind) {
            // The indexes can have all that is needed for the first of these.
            .rows, .ordered => switch (self.below(3)) {
                0 => try std.mem.join(self.arena, ", ", keys.items),
                1 => try std.mem.join(self.arena, ", ", names.items),
                else => try self.format("{s}, {s}, z.pad", .{ joined[0].columns[0], column }),
            },
            .all_rows => try self.format("count(*), count({s}), count(DISTINCT typeof({s}))", .{ column, self.pick(last.columns) }),
            .groups => try self.format("typeof({s}), count(*)", .{column}),
        };
        const columns = try std.mem.replaceOwned(u8, self.arena, result, "z.pad", try self.format("{s}.pad", .{aliases[joined.len - 1]}));
        var rest: Io.Writer.Allocating = .init(self.arena);
        switch (kind) {
            .rows, .all_rows => {},
            .ordered => {
                try rest.writer.writeAll(" ORDER BY ");
                if (self.chance(1, 2)) try rest.writer.print("{s}{s}, ", .{ self.pick(names.items), self.pick(&directions) });
                const direction = self.pick(&.{ "", "", " DESC" });
                for (order.items, 0..) |term, i| try rest.writer.print("{s}{s}{s}", .{ if (i == 0) "" else ", ", term, direction });
                if (self.chance(1, 2)) try self.limit(&rest.writer, false);
            },
            .groups => try rest.writer.print(" GROUP BY typeof({s}) ORDER BY 1", .{column}),
        }
        for (every_order.items) |*one| one.* = try self.format("SELECT {s} FROM {s}{s}", .{ columns, one.*, rest.written() });
        return .{
            .sql = try self.format("SELECT {s} FROM {s}{s}", .{ columns, with.written(), rest.written() }),
            .without_index = try self.format("SELECT {s} FROM {s}{s}", .{ columns, without.written(), rest.written() }),
            .column_count = 1 + std.mem.count(u8, columns, ","),
            .has_limit = std.mem.find(u8, rest.written(), " LIMIT ") != null,
            .is_ordered = kind == .ordered or kind == .groups,
            .has_aggregate = kind == .all_rows,
            .is_grouped = kind == .groups,
            .table_count = joined.len,
            .keeps_table_order = keeps_table_order,
            .in_every_order = every_order.items,
            .has_left_join = has_left_join,
        };
    }

    /// The same table with `alias` before the name of each column.
    fn qualified(self: *Builder, from: *const IndexedTable, alias: []const u8) !IndexedTable {
        const keys = try self.arena.alloc(IndexedTable.Key, from.keys.len);
        for (keys, from.keys) |*to, *key| to.* = .{ .columns = try self.qualifiedNames(key.columns, alias), .terms = key.terms };
        return .{
            .name = from.name,
            .columns = try self.qualifiedNames(from.columns, alias),
            .keys = keys,
            .primary_key = if (from.primary_key) |columns| try self.qualifiedNames(columns, alias) else null,
            .literals = from.literals,
        };
    }

    fn qualifiedNames(self: *Builder, columns: []const []const u8, alias: []const u8) ![]const []const u8 {
        const names = try self.arena.alloc([]const u8, columns.len);
        for (names, columns) |*name, column| name.* = try self.format("{s}.{s}", .{ alias, column });
        return names;
    }

    /// Writes a condition that compares `column` with a value of a table before, one of whose columns is in `earlier`. Most can be looked up in an index, and the others show if azito takes one that
    /// cannot.
    fn joinedCondition(self: *Builder, column: []const u8, earlier: []const []const u8) ![]const u8 {
        const name = switch (self.below(20)) {
            0, 1 => try self.format("{s} COLLATE {s}", .{ column, self.pick(&.{ "nocase", "rtrim", "binary" }) }),
            2 => try self.format("+{s}", .{column}),
            else => column,
        };
        const other = self.pick(earlier);
        const value = switch (self.below(14)) {
            0 => try self.format("CAST({s} AS {s})", .{ other, self.pick(&.{ "INT", "TEXT", "REAL", "NUMERIC", "BLOB" }) }),
            1 => try self.format("({s} || '')", .{other}),
            2 => try self.format("({s} + 0)", .{other}),
            3 => try self.format("{s} COLLATE {s}", .{ other, self.pick(&.{ "nocase", "rtrim", "binary" }) }),
            4 => try self.format("coalesce({s}, {s})", .{ other, self.pick(earlier) }),
            else => other,
        };
        const operator = self.pick(&.{ "=", "=", "=", "IS" });
        return if (self.chance(1, 2)) self.format("{s} {s} {s}", .{ name, operator, value }) else self.format("{s} {s} {s}", .{ value, operator, name });
    }

    /// Writes a condition that compares `column` with constants. Most can be looked up in an index, and the others show if azito takes one that cannot.
    fn indexedCondition(self: *Builder, column: []const u8, literals: []const []const u8) ![]const u8 {
        const name = if (self.chance(1, 10)) try self.format("{s} COLLATE {s}", .{ column, self.pick(&.{ "nocase", "rtrim", "binary" }) }) else if (self.chance(1, 15)) try self.format("+{s}", .{column}) else column;
        return switch (self.below(8)) {
            0, 1, 2 => self.format("{s} {s} {s}", .{ name, self.pick(&.{ "=", "=", "IS" }), try self.indexedValue(literals) }),
            3 => self.format("{s} {s} {s}", .{ try self.indexedValue(literals), self.pick(&.{ "=", "IS" }), name }),
            4 => self.format("{s} {s}", .{ name, self.pick(&.{ "IS NULL", "ISNULL", "IS NOT NULL" }) }),
            else => in: {
                var out: Io.Writer.Allocating = .init(self.arena);
                try out.writer.print("{s} IN (", .{name});
                for (0..1 + self.below(6)) |i| try out.writer.print("{s}{s}", .{ if (i == 0) "" else ", ", try self.indexedValue(literals) });
                try out.writer.writeAll(")");
                break :in out.written();
            },
        };
    }

    /// Writes a condition that limits `column` to a range. Most can be used with an index, and the others show if azito takes one that cannot.
    fn rangeCondition(self: *Builder, column: []const u8, from: *const IndexedTable) ![]const u8 {
        const name = switch (self.below(20)) {
            0, 1 => try self.format("{s} COLLATE {s}", .{ column, self.pick(&.{ "nocase", "rtrim", "binary" }) }),
            2 => try self.format("+{s}", .{column}),
            else => column,
        };
        const lower = try self.indexedValue(from.literals);
        const upper = if (self.chance(1, 10)) self.pick(from.columns) else try self.indexedValue(from.literals);
        return switch (self.below(8)) {
            0, 1, 2 => self.format("{s} {s} {s}", .{ name, self.pick(&.{ "<", "<=", ">", ">=" }), lower }),
            3 => self.format("{s} {s} {s}", .{ lower, self.pick(&.{ "<", "<=", ">", ">=" }), name }),
            4 => self.format("{s} NOT BETWEEN {s} AND {s}", .{ name, lower, upper }),
            else => self.format("{s} BETWEEN {s} AND {s}", .{ name, lower, upper }),
        };
    }

    /// One of the values that are in the table, often in another form.
    fn indexedValue(self: *Builder, literals: []const []const u8) ![]const u8 {
        const value = self.pick(literals);
        return switch (self.below(12)) {
            0 => self.format("CAST({s} AS {s})", .{ value, self.pick(&.{ "INT", "TEXT", "REAL", "NUMERIC", "BLOB" }) }),
            1 => self.format("({s} || '')", .{value}),
            2 => self.format("({s} + 0)", .{value}),
            3 => self.format("upper({s})", .{value}),
            4 => self.format("({s} COLLATE {s})", .{ value, self.pick(&.{ "nocase", "rtrim", "binary" }) }),
            else => value,
        };
    }

    /// Makes what comes before a `COLLATE` in a term of an `ORDER BY`.
    fn orderValue(self: *Builder, names: []const []const u8, column_count: usize, has_expressions: bool) ![]const u8 {
        return switch (self.below(6)) {
            0, 1, 2 => self.pick(names),
            3 => self.format("{d}", .{1 + self.below(column_count)}),
            // If this is only a number with signs, it is that of a column too, and can be out of range.
            else => if (has_expressions) self.format("({s})", .{try self.expressions.source()}) else self.pick(names),
        };
    }

    /// Writes a `LIMIT` in one of its three forms. If `is_bad`, one of its values is not an integer.
    fn limit(self: *Builder, out: *Io.Writer, is_bad: bool) !void {
        const has_offset = self.chance(2, 3);
        const is_bad_offset = has_offset and self.chance(1, 2);
        const count = self.pick(if (is_bad and !is_bad_offset) &bad_limits else &limits);
        if (!has_offset) return out.print(" LIMIT {s}", .{count});
        const offset = self.pick(if (is_bad and is_bad_offset) &bad_limits else &offsets);
        if (self.chance(1, 3)) try out.print(" LIMIT {s}, {s}", .{ offset, count }) else try out.print(" LIMIT {s} OFFSET {s}", .{ count, offset });
    }

    /// Writes one of the conditions between the `AND`s of a `WHERE`. Most have a form for which sqlite3 can use an index or the rowid.
    fn condition(self: *Builder, out: *Io.Writer, names: []const []const u8, literals: []const []const u8) !void {
        const name = self.pick(names);
        switch (self.below(12)) {
            0...2 => try out.print("{s}{s}{s}", .{ name, self.pick(&comparisons), self.pick(literals) }),
            3 => try out.print("{s}{s}{s}", .{ self.pick(literals), self.pick(&comparisons), name }),
            4 => try out.print("{s}{s}{s}", .{ name, self.pick(&comparisons), self.pick(names) }),
            5 => try out.print("{s} {s}BETWEEN {s} AND {s}", .{ name, self.pick(&.{ "", "", "NOT " }), self.pick(literals), self.pick(literals) }),
            6 => {
                try out.print("{s} {s}IN (", .{ name, self.pick(&.{ "", "", "NOT " }) });
                for (0..self.below(5)) |i| try out.print("{s}{s}", .{ if (i == 0) "" else ", ", self.pick(literals) });
                try out.writeAll(")");
            },
            7 => try out.print("{s}{s}", .{ name, self.pick(&.{ " IS NULL", " NOTNULL", " IS NOT NULL" }) }),
            8 => if (self.chance(1, 2)) {
                try out.print("{s} {s}LIKE {s}", .{ name, self.pick(&.{ "", "", "NOT " }), self.pick(&patterns) });
            } else {
                try out.print("{s} {s}GLOB {s}", .{ name, self.pick(&.{ "", "", "NOT " }), self.pick(&globs) });
            },
            9 => {
                try out.print("({s}{s}{s}", .{ name, self.pick(&comparisons), self.pick(literals) });
                try out.print(" OR {s}{s}{s})", .{ self.pick(names), self.pick(&comparisons), self.pick(literals) });
            },
            else => try self.expressionCondition(out),
        }
    }

    /// Writes an expression as a condition. If it can have a collation that does not exist, sqlite3 cannot use it to look for rows.
    fn expressionCondition(self: *Builder, out: *Io.Writer) !void {
        try out.print("{s}({s})", .{ if (self.expressions.trouble == .collation) "+" else "", try self.expressions.source() });
    }

    /// Makes an expression for the result of a statement with the aggregate functions `calls`. `mixed` has columns outside of these too.
    fn expressionOfGroup(self: *Builder, calls: []const []const u8, mixed: []const []const u8) ![]const u8 {
        const before = self.expressions;
        defer self.expressions = before;
        self.useGroup(calls, mixed);
        return self.expressions.source();
    }

    /// Lets the next expressions be about `mixed`. But if something in them can be refused when it is computed, they are only about `calls`. The
    /// other values come from one row, and sqlite3 does not always promise which one.
    fn useGroup(self: *Builder, calls: []const []const u8, mixed: []const []const u8) void {
        const can_be_refused = self.expressions.trouble == .computed;
        self.expressions.columns = if (can_be_refused) calls else mixed;
        if (can_be_refused) self.expressions.failures = if (self.expressions.can_fail) &group_overflows else &group_bad_escapes;
    }

    /// Makes a condition in one of the forms that limit the rowid.
    fn rowidCondition(self: *Builder) ![]const u8 {
        const name = self.pick(&.{ "rowid", "rowid", "oid", "(_rowid_)", "rowid COLLATE nocase" });
        const comparison = self.pick(&.{ "=", "==", "IS", "<", "<=", ">", ">=" });
        return switch (self.below(7)) {
            0, 1 => self.format("{s} {s} {s}", .{ name, comparison, try self.rowidValue() }),
            2 => self.format("{s} {s} {s}", .{ try self.rowidValue(), comparison, name }),
            3 => self.format("{s} BETWEEN {s} AND {s}", .{ name, try self.rowidValue(), try self.rowidValue() }),
            4 => self.format("({s} > {s} AND {s} <= {s})", .{ name, try self.rowidValue(), name, try self.rowidValue() }),
            5 => self.format("({s} = {s} OR {s} {s} {s})", .{ name, try self.rowidValue(), name, comparison, try self.rowidValue() }),
            else => in: {
                var out: Io.Writer.Allocating = .init(self.arena);
                try out.writer.print("{s} IN (", .{name});
                for (0..1 + self.below(8)) |i| try out.writer.print("{s}{s}", .{ if (i == 0) "" else ", ", try self.rowidValue() });
                try out.writer.writeAll(")");
                break :in out.written();
            },
        };
    }

    fn rowidValue(self: *Builder) ![]const u8 {
        // There are at most 30 rows, and an `INTEGER PRIMARY KEY` is mostly at most 40.
        return if (self.chance(1, 3)) self.pick(&rowid_values) else self.format("{d}", .{self.random.intRangeAtMost(i64, 1, 40)});
    }

    /// Makes a statement that sorts by a name for a column with a `COLLATE`. Where that name is in the term decides which collation counts.
    /// Nothing leaves out rows or comes before the term, so that a wrong collation shows in the order.
    fn queryOfAlias(self: *Builder, from: *const Table) !Query {
        const written = self.pick(&.{ " COLLATE nocase", " COLLATE NOCASE", " COLLATE rtrim", " COLLATE binary" });
        const other = self.pick(&order_collations);
        const term = switch (self.below(8)) {
            0 => "z",
            1 => "+z",
            2 => "CAST(z AS TEXT)",
            3 => "z || ''",
            4 => "substr(z, 1)",
            5 => "CASE WHEN 1 THEN z END",
            6 => try self.format("z || (''{s})", .{other}),
            else => try self.format("(''{s}) || z", .{other}),
        };
        var sql: Io.Writer.Allocating = .init(self.arena);
        const out = &sql.writer;
        // With the rowid, all rows are different, so it does not matter in which order they are read.
        const is_distinct = from.has_rowid and self.chance(1, 4);
        try out.print("SELECT {s}{s}{s} AS z, {s} FROM {s} ORDER BY {s}{s}", .{ if (is_distinct) "DISTINCT " else "", self.pick(from.columns), written, from.key[0], from.name, term, self.pick(&directions) });
        for (from.key) |column| try out.print(", {s}", .{column});
        const has_limit = self.chance(1, 3);
        if (has_limit) try self.limit(out, false);
        return .{ .sql = sql.written(), .column_count = 2, .has_limit = has_limit, .is_ordered = true, .is_distinct = is_distinct };
    }

    /// Makes a statement with aggregate functions, or one that has them where there can be none.
    fn queryOfAllRows(self: *Builder, from: *const Table) !Query {
        const is_misused = self.chance(1, 6);
        const has_overflows = self.chance(1, 2);
        self.expressions.trouble = if (is_misused or self.chance(3, 4)) .none else self.random.enumValue(Expressions.Trouble);
        self.expressions.failures = if (has_overflows) &Expressions.overflows else &Expressions.bad_escapes;
        self.expressions.can_fail = self.expressions.trouble == .computed and has_overflows;
        var names: std.ArrayList([]const u8) = .empty;
        try names.appendSlice(self.arena, from.columns);
        if (from.has_rowid) try names.append(self.arena, "rowid");
        self.expressions.columns = names.items;

        const calls = try self.arena.alloc([]const u8, 1 + self.below(4));
        for (calls) |*call| call.* = try self.aggregateCall(from.has_rowid, names.items);
        // Most values beside the functions are those of one row.
        var mixed: std.ArrayList([]const u8) = .empty;
        for (0..2) |_| try mixed.appendSlice(self.arena, calls);
        for (0..2) |_| try mixed.append(self.arena, self.pick(names.items));

        const misuse: enum { none, result, condition, order, limit } = if (!is_misused) .none else switch (self.below(5)) {
            0, 1 => .result,
            2 => .condition,
            3 => .order,
            else => .limit,
        };
        var sql: Io.Writer.Allocating = .init(self.arena);
        const out = &sql.writer;
        try out.writeAll(if (self.chance(1, 6)) "SELECT DISTINCT " else "SELECT ");
        // Without a function in the result, there can be none in the `ORDER BY`.
        const has_aggregate = misuse != .order and (misuse != .condition or self.chance(1, 2));
        const column_count = 1 + self.below(4);
        const first = self.below(column_count);
        for (0..column_count) |i| {
            if (i > 0) try out.writeAll(", ");
            if (!has_aggregate) {
                try out.writeAll(self.pick(names.items));
            } else if (i == first) {
                try out.writeAll(if (misuse == .result) self.pick(&misused_calls) else calls[0]);
            } else switch (self.below(5)) {
                0, 1 => try out.writeAll(self.pick(calls)),
                2, 3 => try out.writeAll(self.pick(names.items)),
                else => try out.writeAll(try self.expressionOfGroup(calls, mixed.items)),
            }
        }
        try out.print(" FROM {s} NOT INDEXED", .{from.name});

        // From here on, nothing is refused for the values of a row.
        if (self.expressions.trouble == .computed) {
            self.expressions.trouble = .none;
            self.expressions.can_fail = false;
        }
        self.expressions.columns = names.items;
        var condition_count: usize = self.below(3);
        for (0..condition_count) |i| {
            try out.writeAll(if (i == 0) " WHERE +(" else " AND +(");
            try self.condition(out, names.items, from.literals);
            try out.writeAll(")");
        }
        if (misuse == .condition) {
            try out.print(" {s} {s}", .{ if (condition_count == 0) "WHERE" else "AND", self.pick(&misused_conditions) });
            condition_count += 1;
        }
        // For one row, sqlite3 does not look at the `ORDER BY`.
        const rowid_condition: ?[]const u8 = if (misuse != .order and from.has_rowid and self.chance(1, 3)) try self.rowidCondition() else null;
        if (rowid_condition) |text| {
            // For an `OR`, sqlite3 can look for the rows of one side after the other.
            const is_pinned = std.mem.find(u8, text, " OR ") != null;
            try out.print(" {s} {s}({s})", .{ if (condition_count == 0) "WHERE" else "AND", if (is_pinned) "+" else "", text });
        }
        var having: ?[]const u8 = null;
        if (misuse == .none and self.chance(1, 4)) {
            having = try self.havingCondition(calls, mixed.items, names.items, from.literals);
            try out.print(" HAVING {s}", .{having.?});
        }
        if (misuse == .order) {
            try out.print(" ORDER BY {s}{s}", .{ if (from.has_rowid and self.chance(1, 3)) "rowid, " else "", if (self.chance(1, 2)) "count(*)" else self.pick(calls) });
        } else if (misuse == .none and self.chance(1, 4)) {
            // This changes nothing, but the functions in it are computed.
            try out.print(" ORDER BY {s}{s}", .{ try self.aggregateCall(from.has_rowid, names.items), self.pick(&directions) });
            if (self.chance(1, 2)) try out.print(", {s}", .{self.pick(names.items)});
        }
        const has_limit = misuse != .limit and self.chance(1, 5);
        if (misuse == .limit) try out.print(" LIMIT {s}", .{self.pick(&.{ "count(*)", "1 OFFSET max(1)", "1 + sum(2)" })});
        if (has_limit) try self.limit(out, false);
        return .{ .sql = sql.written(), .column_count = column_count, .has_limit = has_limit, .has_aggregate = !is_misused, .is_misused = is_misused, .having = having };
    }

    /// Makes a statement with a `GROUP BY`.
    fn queryOfGroups(self: *Builder, from: *const Table) !Query {
        const misuse: enum { none, range, aggregate, alias, having } = if (self.chance(9, 10)) .none else switch (self.below(4)) {
            0 => .range,
            1 => .aggregate,
            2 => .alias,
            else => .having,
        };
        const has_overflows = self.chance(1, 2);
        self.expressions.trouble = if (misuse != .none or self.chance(3, 4)) .none else self.random.enumValue(Expressions.Trouble);
        self.expressions.failures = if (has_overflows) &Expressions.overflows else &Expressions.bad_escapes;
        self.expressions.can_fail = self.expressions.trouble == .computed and has_overflows;
        const can_fail_later = self.expressions.trouble == .computed;

        var names: std.ArrayList([]const u8) = .empty;
        for (from.columns) |column| try names.append(self.arena, if (from.has_rowid) column else try self.format("+{s}", .{column}));
        if (from.has_rowid) try names.append(self.arena, "rowid");
        self.expressions.columns = names.items;
        const calls = try self.arena.alloc([]const u8, 1 + self.below(3));
        for (calls) |*call| call.* = try self.aggregateCall(from.has_rowid, names.items);

        // An expression can be only a number, which can be out of range. That would be a second mistake.
        const has_expressions = self.expressions.trouble == .none or can_fail_later;
        const values = try self.arena.alloc([]const u8, if (self.chance(2, 3)) 1 else 2 + self.below(2));
        for (values) |*value| value.* = switch (self.below(8)) {
            0 => self.pick(&.{ "'a'", "NULL", "1.5", "typeof(k)", "+k", "a || ''", "CAST(b AS TEXT)", "a + 0", "b IS NULL", "length(a)" }),
            1 => if (has_expressions) try self.format("({s})", .{try self.expressions.source()}) else self.pick(names.items),
            else => self.pick(names.items),
        };
        // Conditions and columns use the terms often, because most other values beside the functions are those of one row.
        var mixed: std.ArrayList([]const u8) = .empty;
        for (0..2) |_| {
            try mixed.appendSlice(self.arena, calls);
            try mixed.appendSlice(self.arena, values);
        }
        try mixed.append(self.arena, self.pick(names.items));

        var sql: Io.Writer.Allocating = .init(self.arena);
        const out = &sql.writer;
        const is_distinct = self.chance(1, 5);
        try out.writeAll(if (is_distinct) "SELECT DISTINCT " else "SELECT ");
        // How each term is written in the `GROUP BY`. If it is a column of the result too, that can be by its number or name.
        const terms = try self.arena.dupe([]const u8, values);
        const column_count = 1 + self.below(4);
        for (0..column_count) |i| {
            if (i > 0) try out.writeAll(", ");
            switch (self.below(8)) {
                0, 1, 2 => {
                    const place = self.below(values.len);
                    try out.print("{s} AS z{d}", .{ values[place], i });
                    terms[place] = switch (self.below(3)) {
                        0 => values[place],
                        1 => try self.format("{d}", .{i + 1}),
                        else => try self.format("z{d}", .{i}),
                    };
                },
                3, 4, 5 => try out.writeAll(self.pick(calls)),
                6 => try out.writeAll(self.pick(names.items)),
                else => try out.writeAll(try self.expressionOfGroup(calls, mixed.items)),
            }
        }
        if (misuse == .alias) try out.writeAll(", count(*) AS total");
        for (terms) |*term| term.* = try self.format("{s}{s}", .{ term.*, self.pick(&order_collations) });

        try out.print(" FROM {s} NOT INDEXED", .{from.name});
        // Nothing is refused in these for the values of a row.
        const trouble = self.expressions.trouble;
        const can_fail = self.expressions.can_fail;
        if (can_fail_later) {
            self.expressions.trouble = .none;
            self.expressions.can_fail = false;
        }
        for (0..self.below(3)) |i| {
            try out.writeAll(if (i == 0) " WHERE +(" else " AND +(");
            try self.condition(out, names.items, from.literals);
            try out.writeAll(")");
        }
        if (misuse != .having) for (terms, 0..) |term, i| try out.print("{s}{s}", .{ if (i == 0) " GROUP BY " else ", ", term });
        switch (misuse) {
            .none, .having => {},
            .range => try out.print(", {s}", .{self.pick(&.{ "0", "99", "-1", "99 COLLATE nocase" })}),
            .aggregate => try out.print(", {s}", .{self.pick(&.{ "count(*)", "abs(max(k))", "1 + sum(a)" })}),
            .alias => try out.writeAll(", total + 1"),
        }

        var having: ?[]const u8 = null;
        if (misuse == .having) {
            // Without a function in the result, this is a mistake.
            var plain: Io.Writer.Allocating = .init(self.arena);
            try plain.writer.print("SELECT {s} FROM {s} HAVING {s}", .{ self.pick(names.items), from.name, self.pick(&.{ "1", "k > 2", "count(*) > 0", "sum(a) IS NULL" }) });
            return .{ .sql = plain.written(), .column_count = 1, .is_misused = true };
        }
        if (self.chance(1, 2)) {
            self.expressions.trouble = trouble;
            self.expressions.can_fail = can_fail;
            having = try self.havingCondition(calls, mixed.items, values, from.literals);
            try out.print(" HAVING {s}", .{having.?});
        }

        const has_limit_alone = from.has_rowid and self.chance(1, 5);
        const is_ordered = !has_limit_alone and self.chance(1, 2);
        if (is_ordered) {
            try out.writeAll(" ORDER BY ");
            // With nothing before the terms, sqlite3 does not sort the groups again.
            if (self.chance(1, 2)) for (0..1 + self.below(2)) |_| try out.print("{s}{s}, ", .{ self.pick(mixed.items), self.pick(&directions) });
            for (terms, 0..) |term, i| try out.print("{s}{s}{s}", .{ if (i == 0) "" else ", ", term, self.pick(&directions) });
        }
        const has_limit = has_limit_alone or (is_ordered and !can_fail_later and self.chance(1, 3));
        if (has_limit) try self.limit(out, false);
        return .{
            .sql = sql.written(),
            .column_count = column_count + @intFromBool(misuse == .alias),
            .has_limit = has_limit,
            .is_ordered = is_ordered,
            .is_distinct = is_distinct,
            .is_grouped = misuse == .none,
            .is_misused = misuse != .none,
            .having = having,
        };
    }

    /// Makes the condition of a `HAVING`. `values` can be used beside the functions, and an expression is made from `calls` or `mixed`.
    fn havingCondition(self: *Builder, calls: []const []const u8, mixed: []const []const u8, values: []const []const u8, literals: []const []const u8) ![]const u8 {
        const before = self.expressions;
        defer self.expressions = before;
        self.useGroup(calls, mixed);
        var out: Io.Writer.Allocating = .init(self.arena);
        for (0..1 + self.below(2)) |i| {
            if (i > 0) try out.writer.writeAll(" AND ");
            switch (self.below(8)) {
                0, 1 => try out.writer.print("count(*) {s} {d}", .{ self.pick(&.{ ">", "<", "=", "<>" }), 1 + self.below(3) }),
                2 => try out.writer.print("{s}{s}{s}", .{ self.pick(calls), self.pick(&comparisons), self.pick(literals) }),
                3 => try out.writer.writeAll(self.pick(&.{ "0", "1", "false", "0.0", "NULL", "1 = 1", "typeof(1) = 'integer'" })),
                4 => try self.expressionCondition(&out.writer),
                else => try self.condition(&out.writer, values, literals),
            }
        }
        return out.written();
    }

    /// Makes a statement on two or three tables.
    fn join(self: *Builder, tables: []const Table) !Query {
        const kind: enum { rows, distinct, all_rows, groups } = switch (self.below(8)) {
            0...3 => .rows,
            4 => .distinct,
            5 => .all_rows,
            else => .groups,
        };
        const mistake: enum { none, computed, column, condition, shared, later } = switch (self.below(40)) {
            0...3 => .computed,
            4, 5 => .column,
            6, 7 => .condition,
            8 => .shared,
            9 => .later,
            else => .none,
        };
        const has_aggregate = kind == .all_rows or kind == .groups;
        const is_ordered = kind != .all_rows and self.chance(1, 2);
        // sqlite3 does not compute every row if there is a `LIMIT`.
        const has_limit = mistake != .computed and (if (kind == .groups) is_ordered else kind != .all_rows) and self.chance(1, 3);
        const is_pinned = kind != .rows or (has_limit and !is_ordered);

        const Joined = struct {
            table: *const Table,
            name: []const u8,
            /// How it is joined with the tables before it. The first one has none of this.
            outer: enum { none, left, right, full } = .none,
            match: enum { none, on, using, natural } = .none,
            /// The columns that it shares with the tables before it. A `*` leaves these out.
            shared: []const []const u8 = &.{},
            /// How many of `names` are those of this table and the ones before it.
            name_count: usize = 0,
        };
        const joined = try self.arena.alloc(Joined, if (mistake == .later) 3 else 2 + self.below(2));
        const bad_place = if (mistake == .condition) self.below(joined.len) else null;
        var has_left_join = false;
        var has_right_join = false;
        var has_shared_columns = false;
        for (joined, 0..) |*one, i| {
            one.* = .{ .table = &tables[self.below(tables.len)], .name = ([_][]const u8{ "x", "y", "\"z z\"" })[i] };
            if (i == 0) continue;
            one.outer = switch (self.below(if (mistake == .later and i == 1) 4 else 8)) {
                0, 1 => .left,
                2 => .right,
                3 => .full,
                else => .none,
            };
            const has_outer_join = has_left_join or has_right_join;
            has_left_join = has_left_join or one.outer == .left;
            has_right_join = has_right_join or one.outer == .right or one.outer == .full;
            one.match = switch (self.below(8)) {
                0...2 => .on,
                3, 4 => .using,
                5 => .natural,
                else => .none,
            };
            if (i == bad_place or (mistake == .later and i == 1)) one.match = .on;
            if (mistake == .shared) one.match = .using;
            // If a column is first in a table that can have a row of NULLs, this would make the join of that one an ordinary one.
            if (one.match == .natural and is_pinned and has_outer_join and one.outer == .none) one.match = .using;
            // Without this, most statements would be refused, because both tables before this one have the column.
            const is_shared_before = i == 1 or if (one.match == .natural) joined[1].match == .natural else joined[1].shared.len > 0;
            const keeps_shared = has_right_join and i == 2 and !self.chance(1, 8);
            if (keeps_shared and !is_shared_before and (one.match == .using or one.match == .natural) and mistake != .shared) one.match = .on;
            var shared: std.ArrayList([]const u8) = .empty;
            switch (one.match) {
                .none, .on => {},
                // The first table has all of these.
                .using => if (keeps_shared and is_shared_before) {
                    try shared.append(self.arena, self.pick(joined[1].shared));
                } else {
                    const first = if (self.chance(1, 2)) 0 else self.below(required_columns.len);
                    try shared.append(self.arena, required_columns[first]);
                    if (self.chance(1, 4)) try shared.append(self.arena, required_columns[(first + 1) % required_columns.len]);
                },
                .natural => for (one.table.columns) |column| {
                    for (joined[0..i]) |before| if (contains(before.table.columns, column)) {
                        try shared.append(self.arena, column);
                        break;
                    };
                },
            }
            one.shared = shared.items;
            has_shared_columns = has_shared_columns or shared.items.len > 0;
        }
        var names: std.ArrayList([]const u8) = .empty;
        var literals: std.ArrayList([]const u8) = .empty;
        // A term of a `GROUP BY` and an argument have a `+`, so that sqlite3 does not change the order in which it reads a table for them.
        const sign = if (has_aggregate) "+" else "";
        // A name that every table shares needs no table before it.
        for (required_columns) |column| {
            for (joined[1..]) |*one| {
                if (!contains(one.shared, column)) break;
            } else try names.append(self.arena, try self.format("{s}{s}", .{ sign, column }));
        }
        for (joined) |*one| {
            for (one.table.columns) |column| try names.append(self.arena, try self.format("{s}{s}.{s}", .{ sign, one.name, column }));
            if (one.table.has_rowid) try names.append(self.arena, try self.format("{s}{s}.{s}", .{ sign, one.name, self.pick(&.{ "rowid", "oid", "_ROWID_" }) }));
            try literals.appendSlice(self.arena, one.table.literals);
            one.name_count = names.items.len;
        }
        self.expressions.columns = names.items;
        self.expressions.trouble = if (mistake == .computed) .computed else .none;
        const has_overflows = self.chance(1, 2);
        self.expressions.failures = if (has_overflows) &join_overflows else &join_bad_escapes;
        self.expressions.can_fail = mistake == .computed and has_overflows;

        const calls = try self.arena.alloc([]const u8, 1 + self.below(3));
        if (has_aggregate) for (calls) |*call| {
            // More than one table has the column.
            call.* = try std.mem.replaceOwned(u8, self.arena, try self.aggregateCall(false, names.items), "length(k)", "length(x.k)");
        };
        const terms = try self.arena.alloc([]const u8, 1 + self.below(2));
        for (terms) |*term| term.* = self.pick(names.items);

        var sql: Io.Writer.Allocating = .init(self.arena);
        const out = &sql.writer;
        try out.writeAll(if (kind == .distinct) "SELECT DISTINCT " else "SELECT ");
        var column_count: usize = 0;
        // The names of columns of the result. An `ON` can use them too, even alone.
        var aliases: std.ArrayList([]const u8) = .empty;
        for (0..1 + self.below(if (kind == .distinct) 2 else 4)) |i| {
            if (i > 0) try out.writeAll(", ");
            column_count += 1;
            switch (self.below(if (has_aggregate) 8 else 10)) {
                0...2 => try out.writeAll(self.pick(names.items)),
                3...5 => try out.writeAll(if (i == 0 and kind == .all_rows) calls[0] else switch (kind) {
                    .rows, .distinct => self.pick(names.items),
                    .all_rows => self.pick(calls),
                    .groups => if (self.chance(1, 2)) self.pick(calls) else self.pick(terms),
                }),
                6, 7 => {
                    try out.print("({s})", .{if (has_aggregate) try self.expressionOfGroup(calls, names.items) else try self.expressions.source()});
                    if (!has_aggregate and self.chance(1, 2)) {
                        const alias = try self.format("z{d}", .{i});
                        try out.print("{s} AS {s}", .{ if (mistake == .computed) "" else self.pick(&order_collations), alias });
                        // From the conditions on, nothing is refused for the values of a row.
                        if (mistake != .computed) try aliases.append(self.arena, alias);
                    }
                },
                8 => {
                    try out.writeAll("*");
                    column_count -= 1;
                    for (joined) |one| column_count += one.table.columns.len - one.shared.len;
                },
                else => {
                    const one = joined[self.below(joined.len)];
                    try out.print("{s}.*", .{one.name});
                    column_count += one.table.columns.len - 1;
                },
            }
        }
        // Without a function in the result, there would be a row for each row of the tables.
        if (kind == .all_rows) {
            try out.print(", {s}", .{calls[0]});
            column_count += 1;
        }
        // So that sqlite3 does not leave out the table, and the mistake with it.
        if (bad_place) |place| if (joined[place].outer != .none) {
            try out.print(", {s}{s}.k", .{ sign, joined[place].name });
            column_count += 1;
        };
        if (mistake == .column) {
            try out.print(", {s}", .{self.pick(&bad_join_parts)});
            column_count += 1;
        }

        self.expressions.trouble = .none;
        self.expressions.can_fail = false;
        try names.appendSlice(self.arena, aliases.items);
        self.expressions.columns = names.items;
        // How a condition that does not belong to an outer join is kept from changing how the tables are read.
        const pin: Pin = if (!is_pinned) .none else if (has_left_join or has_right_join) .truth else .sign;
        try out.writeAll(" FROM ");
        for (joined, 0..) |one, i| {
            if (one.match == .natural) try out.writeAll(" NATURAL");
            if (i > 0) try out.writeAll(switch (one.outer) {
                .left => " LEFT JOIN ",
                .right => " RIGHT JOIN ",
                .full => " FULL JOIN ",
                .none => if (is_pinned)
                    " CROSS JOIN "
                else
                    self.pick(if (one.match == .natural) &.{ " JOIN ", " INNER JOIN ", " CROSS JOIN " } else &.{ ", ", " JOIN ", " INNER JOIN ", " CROSS JOIN " }),
            });
            try out.print("{s}{s}{s}", .{ one.table.name, self.pick(&.{ " ", " AS " }), one.name });
            if (is_pinned or self.chance(1, 8)) try out.writeAll(" NOT INDEXED");
            if (one.match == .using) {
                const written = if (mistake == .shared and i == joined.len - 1) self.pick(&bad_shared_columns) else try std.mem.join(self.arena, ", ", one.shared);
                try out.print(" USING ({s})", .{written});
            }
            if (one.match == .on) {
                try out.writeAll(" ON ");
                if (mistake == .later and i == 1) try out.print("{s} IS NOT {s} AND ", .{ names.items[0], try self.format("{s}.k", .{joined[2].name}) });
                // What an `ON` names can be joined later, but not with an outer join. There, the name of a column of the result can be alone.
                const is_outer = one.outer != .none;
                const known = if (is_outer or has_right_join) names.items[0..one.name_count] else names.items;
                self.expressions.columns = known;
                defer self.expressions.columns = names.items;
                // Beside another condition, such a name cannot stand for a later table, and that would be a second mistake.
                const known_aliases: []const []const u8 = if ((is_outer or has_right_join) and (is_pinned or mistake != .none)) &.{} else aliases.items;
                for (0..if (self.chance(1, 5)) 2 else 1) |j| {
                    if (j > 0) try out.writeAll(" AND ");
                    if (i == bad_place and j == 0) try out.print("+({s}) AND ", .{self.pick(&bad_join_parts)});
                    try self.joinCondition(out, known, known_aliases, literals.items, if (is_outer and is_pinned) .sign else pin);
                }
            }
        }
        // With many conditions, hardly any row is left.
        for (0..self.below(2) + @intFromBool(bad_place == 0)) |i| {
            try out.writeAll(if (i == 0) " WHERE " else " AND ");
            if (bad_place == 0 and i == 0) try out.print("+({s}) AND ", .{self.pick(&bad_join_parts)});
            try self.joinCondition(out, names.items, aliases.items, literals.items, pin);
        }

        if (kind == .groups) {
            for (terms, 0..) |term, i| try out.print("{s}{s}", .{ if (i == 0) " GROUP BY " else ", ", term });
            if (self.chance(1, 4)) try out.print(" HAVING {s}", .{self.pick(&.{ "count(*) > 1", "count(*) < 3", calls[0], terms[0] })});
        }
        if (is_ordered) {
            try out.writeAll(" ORDER BY ");
            // No table is stored in this order, so sqlite3 has to sort the rows and reads each table from its start.
            if (kind != .rows) try out.print("typeof({s}), ", .{if (kind == .groups) terms[0] else names.items[0]});
            for (0..self.below(3)) |_| {
                const value = if (kind == .groups) self.pick(if (self.chance(1, 2)) calls else terms) else if (self.chance(1, 3)) try self.format("{d}", .{1 + self.below(column_count)}) else self.pick(names.items);
                try out.print("{s}{s}{s}, ", .{ value, self.pick(&order_collations), self.pick(&directions) });
            }
            // No two rows are equal in the keys of all tables, and no two groups in all terms.
            if (kind == .groups) {
                for (terms, 0..) |term, i| try out.print("{s}{s}{s}", .{ if (i == 0) "" else ", ", term, self.pick(&directions) });
            } else for (joined, 0..) |one, i| for (one.table.key, 0..) |column, j| {
                try out.print("{s}{s}.{s}{s}", .{ if (i + j == 0) "" else ", ", one.name, column, self.pick(&directions) });
            };
        }
        if (has_limit) try self.limit(out, false);
        return .{
            .sql = sql.written(),
            .column_count = column_count,
            .has_limit = has_limit,
            .is_ordered = is_ordered,
            .is_distinct = kind == .distinct,
            .has_aggregate = kind == .all_rows,
            .is_grouped = kind == .groups,
            .table_count = joined.len,
            .has_left_join = has_left_join,
            .has_right_join = has_right_join,
            .has_shared_columns = has_shared_columns,
        };
    }

    const Pin = enum { none, sign, truth };

    fn contains(columns: []const []const u8, column: []const u8) bool {
        for (columns) |other| if (std.mem.eql(u8, other, column)) return true;
        return false;
    }

    /// Writes a condition on the tables of a join. Most compare two columns, often of two tables.
    fn joinCondition(self: *Builder, out: *Io.Writer, names: []const []const u8, aliases: []const []const u8, literals: []const []const u8, pin: Pin) !void {
        if (pin != .none) try out.writeAll("+(");
        switch (self.below(8)) {
            0, 1 => try out.print("{s} = {s}{s}", .{ self.pick(names), self.pick(names), self.pick(&.{ "", "", "", "", " COLLATE nocase", " COLLATE binary" }) }),
            2, 3 => try out.print("{s}{s}{s}", .{ self.pick(names), self.pick(&.{ " <> ", " < ", " >= ", " IS NOT " }), self.pick(names) }),
            4 => try out.writeAll(if (aliases.len > 0) self.pick(aliases) else self.pick(names)),
            // A range or a list, in the forms that limit the rowid.
            5 => if (self.chance(1, 2)) {
                try out.print("{s}{s}{d}", .{ self.pick(names), self.pick(&.{ " < ", " <= ", " > ", " >= ", " = " }), 1 + self.below(12) });
            } else {
                try out.print("{s} IN ({d}, {d}, {s})", .{ self.pick(names), 1 + self.below(12), 1 + self.below(12), self.pick(literals) });
            },
            else => try self.condition(out, names, literals),
        }
        try out.writeAll(switch (pin) {
            .none => "",
            .sign => ")",
            .truth => ") IS TRUE",
        });
    }

    /// Makes a call of an aggregate function with the right number of arguments.
    fn aggregateCall(self: *Builder, has_rowid: bool, names: []const []const u8) ![]const u8 {
        if (self.chance(1, 5)) return self.pick(&.{ "count(*)", "count(*)", "count()" });
        // Refused if there are two rows.
        if (self.chance(1, 12)) return self.pick(&.{ "sum(9223372036854775807)", "sum(DISTINCT 9223372036854775800 + length(k))", "sum(-9223372036854775807)" });
        // With no other function beside it, this needs only one row.
        if (has_rowid and self.chance(1, 6)) return self.pick(&.{ "max(rowid)", "min(rowid)", "max(oid)", "min(DISTINCT rowid)" });
        const argument = if (self.chance(2, 3)) self.pick(names) else try self.format("({s})", .{try self.expressions.source()});
        const sign = if (has_rowid) "" else "+";
        const name = self.pick(&aggregate_names);
        const quantifier = self.pick(&.{ "", "", "", "DISTINCT ", "ALL " });
        const collation = self.pick(&order_collations);
        // A `DISTINCT` allows only one argument.
        const has_separator = std.ascii.eqlIgnoreCase(name, "group_concat") and !std.mem.eql(u8, quantifier, "DISTINCT ") and self.chance(2, 3);
        const separator = if (!has_separator) "" else if (self.chance(1, 3)) try self.format(", {s}{s}", .{ sign, self.pick(names) }) else try self.format(", {s}", .{self.pick(&separators)});
        return self.format("{s}({s}{s}{s}{s}{s})", .{ name, quantifier, sign, argument, collation, separator });
    }

    /// Makes a statement whose values are all constants. It gives one row at most.
    fn queryWithoutTable(self: *Builder) !Query {
        self.expressions.columns = &.{ "1", "-2.5", "'abc'", "NULL", "x'31'" };
        // The other mistakes use columns.
        self.expressions.trouble = if (self.chance(1, 6)) .number else .none;
        self.expressions.can_fail = false;
        if (self.chance(1, 5)) return .{
            .sql = try self.format("SELECT {s}, count(*), {s}{s}", .{ try self.aggregateCall(false, &.{ "1", "'2'", "NULL", "0.5" }), try self.aggregateCall(false, &.{ "3", "x'31'" }), self.pick(&.{ "", " WHERE 1", " WHERE 0", " ORDER BY sum(1)" }) }),
            .column_count = 3,
            .has_aggregate = true,
        };
        var sql: Io.Writer.Allocating = .init(self.arena);
        const column_count = 1 + self.below(3);
        const is_distinct = self.chance(1, 4);
        const start = if (is_distinct) "SELECT DISTINCT " else "SELECT ";
        for (0..column_count) |i| try sql.writer.print("{s}{s}", .{ if (i == 0) start else ", ", try self.expressions.source() });
        if (self.chance(1, 2)) try sql.writer.print(" WHERE {s}", .{try self.expressions.source()});
        // There is nothing to sort, so sqlite3 does not even refuse a number that is too big here.
        const is_ordered = self.chance(1, 3);
        if (is_ordered) try sql.writer.print(" ORDER BY {d}{s}, coalesce({s}, 1)", .{ 1 + self.below(column_count), self.pick(&directions), try self.expressions.source() });
        const has_limit = self.chance(1, 3);
        if (has_limit) try self.limit(&sql.writer, false);
        return .{ .sql = sql.written(), .column_count = column_count, .has_limit = has_limit, .is_ordered = is_ordered, .is_distinct = is_distinct };
    }

    fn compound(self: *Builder, tables: []const Table) !Query {
        const Flaw = enum { none, count, term, number, limit, collation, place, computed };
        const flaw: Flaw = if (self.chance(3, 4)) .none else self.random.enumValue(Flaw);
        const column_count = 1 + self.below(3);
        const select_count = 2 + self.below(4);
        const has_only_all = self.chance(1, 3);
        const has_limit = flaw == .limit or self.chance(1, 3);
        // Without one, the rows that a `LIMIT` lets through depend on the order in which the tables are read, and so does what is refused.
        const is_pinned = has_limit or flaw == .computed;
        const flawed = self.below(select_count);

        var sql: Io.Writer.Allocating = .init(self.arena);
        const out = &sql.writer;
        // What a term of the `ORDER BY` can be.
        var terms: std.ArrayList([]const u8) = .empty;
        var is_all = true;
        for (0..select_count) |i| {
            if (i > 0) {
                const operator = if (has_only_all) " UNION ALL " else self.pick(&.{ " UNION ALL ", " UNION ", " UNION ", " INTERSECT ", " EXCEPT " });
                is_all = is_all and std.mem.eql(u8, operator, " UNION ALL ");
                if (flaw == .place and i == @max(1, flawed)) try out.writeAll(self.pick(&.{ " ORDER BY 1", " LIMIT 1" }));
                try out.writeAll(operator);
            }
            const count = column_count + @intFromBool(flaw == .count and i == flawed);
            try self.compoundPart(out, tables, count, if (flaw == .computed and i == flawed) self.below(count) else null, is_pinned, &terms);
        }

        // Every row counts for what is refused then, and the values of two rows that are the same could differ in an expression.
        const has_order = flaw == .term or flaw == .number or flaw == .collation or self.chance(1, 2);
        const has_collations = is_all or (!has_limit and self.chance(1, 3));
        if (has_order) {
            try out.writeAll(" ORDER BY ");
            for (0..self.below(3)) |_| {
                const term = if (terms.items.len == 0 or self.chance(1, 3)) try self.format("{d}", .{1 + self.below(column_count)}) else self.pick(terms.items);
                try out.print("{s}{s}{s}, ", .{ term, if (has_collations) self.pick(&order_collations) else "", self.pick(&directions) });
            }
            switch (flaw) {
                .term => try out.print("{s}, ", .{self.pick(&.{ "nope", "1.0", "'1'", "?1", "nope(1)", "NULL", "k + 4321", "1 + 1 + 4321" })}),
                .number => try out.print("{s}, ", .{self.pick(&.{ "0", "99", "-1", "+(99)", "4 COLLATE nocase" })}),
                .collation => try out.writeAll("1 COLLATE nope, "),
                else => {},
            }
            for (0..column_count) |i| try out.print("{s}{d}{s}", .{ if (i == 0) "" else ", ", i + 1, self.pick(&directions) });
        }
        if (has_limit) try self.limit(out, flaw == .limit);
        const is_ordered = has_order and (is_all or !has_collations);
        return .{ .sql = sql.written(), .column_count = column_count, .has_limit = has_limit, .is_ordered = is_ordered, .is_combined = true };
    }

    /// Writes one of the `SELECT`s, and adds to `terms` how its columns can be written in the `ORDER BY`. The column with the index `refused` is refused in each row.
    fn compoundPart(self: *Builder, out: *Io.Writer, tables: []const Table, column_count: usize, refused: ?usize, is_pinned: bool, terms: *std.ArrayList([]const u8)) !void {
        const from: ?*const Table = if (self.chance(1, 5)) null else &tables[self.below(tables.len)];
        const names: []const []const u8 = if (from) |table_of_rows| table_of_rows.columns else &.{};
        self.expressions.columns = names;
        const has_functions = from != null and refused == null and self.chance(1, 8);
        try out.writeAll(if (self.chance(1, 8)) "SELECT DISTINCT " else "SELECT ");
        if (refused == null and !has_functions and names.len == column_count and self.chance(1, 2)) {
            try out.writeAll("*");
            try terms.appendSlice(self.arena, names);
        } else for (0..column_count) |i| {
            if (i > 0) try out.writeAll(", ");
            const text = if (i == refused)
                "abs(-9223372036854775808)"
            else if (has_functions)
                // The value of `a` in the first row of a group would depend on the order.
                try self.format("{s}", .{self.pick(&.{ "count(*)", "count(a)", "max(k)", "min(b)", "max(a)" })})
            else if (names.len > 0 and self.chance(2, 3))
                self.pick(names)
            else if (names.len > 0 and self.chance(1, 4))
                try self.format("{s}{s}", .{ self.pick(&.{ "+", "typeof", "hex" }), try self.format("({s})", .{self.pick(names)}) })
            else if (names.len > 0 and self.chance(1, 3))
                try self.expressions.source()
            else
                self.pick(&.{ "1", "2", "1.0", "'1'", "x'31'", "NULL", "'abc'", "'ABC'", "'abc '", "'Abc'", "0", "-0.0", "9007199254740993", "9007199254740992.0", "3" });
            try out.writeAll(text);
            // A number would be that of a column, which there may not be.
            if (std.fmt.parseInt(i64, text, 10)) |_| {} else |_| try terms.append(self.arena, text);
            if (self.chance(1, 6)) try out.writeAll(self.pick(&.{ " COLLATE nocase", " COLLATE rtrim", " COLLATE binary" }));
            if (self.chance(1, 4)) {
                const given = self.pick(&.{ "z", "y", "k", "a" });
                try out.print(" AS {s}", .{given});
                try terms.append(self.arena, given);
            }
        }
        const used = from orelse {
            if (self.chance(1, 8)) try out.writeAll(" WHERE 0");
            return;
        };
        try out.print(" FROM {s}{s}", .{ used.name, if (is_pinned) " NOT INDEXED" else "" });
        for (0..self.below(3)) |i| {
            try out.writeAll(if (i == 0) " WHERE " else " AND ");
            if (is_pinned) try out.writeAll("+(");
            try self.condition(out, names, used.literals);
            if (is_pinned) try out.writeAll(")");
        }
        if (has_functions and self.chance(1, 3)) try out.writeAll(" GROUP BY +k");
    }

    fn format(self: *Builder, comptime text: []const u8, args: anytype) ![]const u8 {
        return std.fmt.allocPrint(self.arena, text, args);
    }

    fn below(self: *Builder, end: usize) usize {
        return self.random.uintLessThan(usize, end);
    }

    fn chance(self: *Builder, numerator: usize, denominator: usize) bool {
        return self.below(denominator) < numerator;
    }

    fn pick(self: *Builder, from: []const []const u8) []const u8 {
        return from[self.below(from.len)];
    }
};

test "query_gen: a seed always makes the same script, and another seed makes another one" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const first = try generate(arena, 1);
    try testing.expectEqualDeep(first, try generate(arena, 1));
    try testing.expectEqual(query_count, first.queries.len);
    const other = try generate(arena, 2);
    try testing.expect(!std.mem.eql(u8, first.setup, other.setup));
    try testing.expect(!std.mem.eql(u8, first.queries[0].sql, other.queries[0].sql));
}

test "query_gen: a seed always makes the same joins, and they have two or three tables" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const first = try generateJoins(arena, 1);
    try testing.expectEqualDeep(first, try generateJoins(arena, 1));
    try testing.expectEqual(join_count, first.queries.len);
    var counts: [2]usize = @splat(0);
    for (first.queries) |query| counts[query.table_count - 2] += 1;
    for (counts) |count| try testing.expect(count > join_count / 5);
}

/// A column that the `SELECT` around it can use.
const SubqueryColumn = struct {
    /// With the name of its table, if it has one.
    written: []const u8,
    /// The name that it has outside of its `SELECT`, with quotes if it needs them.
    name: []const u8,
    /// Whether the value can be one of several that are equal but look different.
    is_open: bool,
};

/// Makes one statement of `generateSubqueries`.
const Subqueries = struct {
    builder: *Builder,
    /// How many items of a `FROM` there are, so that each has its own name.
    source_count: usize = 0,
    /// How deep `SELECT`s can be in the outermost one.
    depth: usize = 0,
    /// What is wrong with the statement.
    flaw: Flaw = .none,
    /// Whether there was a place for `flaw`.
    has_flaw: bool = false,

    const Flaw = enum {
        none,
        /// A column that cannot be computed. If nobody needs it, the statement can still have an answer.
        computed,
        name,
        beside,
        rowid,
        count,
        term,
        limit,
        function,
    };
    const Made = struct { sql: []const u8, columns: []const SubqueryColumn };

    const tables = [_]struct { name: []const u8, columns: []const []const u8 }{
        .{ .name = "t1", .columns = &.{ "id", "n", "s", "c", "r", "v" } },
        .{ .name = "t2", .columns = &.{ "id", "n", "s" } },
        .{ .name = "t3", .columns = &.{ "n", "s", "v" } },
    };
    const constants = [_][]const u8{ "1", "2", "5", "'5'", "'1'", "'a'", "'A'", "'B'", "NULL", "1.5", "2.0", "x'35'", "0", "3" };

    fn query(self: *Subqueries) !Query {
        const b = self.builder;
        if (b.chance(1, 4)) self.flaw = b.random.enumValue(Flaw);
        while (true) {
            self.has_flaw = false;
            self.source_count = 0;
            self.depth = 1 + b.below(3);
            const made = if (self.flaw == .computed) try self.uncomputed() else try self.select(self.depth, null);
            const is_right = std.mem.find(u8, made.sql, "(SELECT ") != null and made.sql.len < 2000;
            if (is_right and (self.flaw == .none or self.has_flaw)) return .{ .sql = made.sql, .column_count = made.columns.len, .is_combined = true };
        }
    }

    /// `SELECT`s on one table in each other, with a column that is refused for each row.
    fn uncomputed(self: *Subqueries) !Made {
        const b = self.builder;
        self.has_flaw = true;
        const values = try b.format("abs(-9223372036854775808 + 0 * length({s})) AS e, {s} AS o", .{ b.pick(&.{ "s", "s", "n" }), b.pick(&.{ "n", "s", "+n" }) });
        const inner = switch (b.below(8)) {
            0 => try b.format("SELECT DISTINCT {s} FROM t2", .{values}),
            1 => try b.format("SELECT {s} FROM t2 UNION ALL SELECT n, s FROM t3", .{values}),
            2 => try b.format("SELECT {s} FROM t2 UNION SELECT n, s FROM t3", .{values}),
            3 => try b.format("SELECT {s} FROM t2 LIMIT 9", .{values}),
            4 => try b.format("SELECT * FROM (SELECT {s} FROM t2)", .{values}),
            // The order is about the columns of `t2`, and not about those of `values` in the same places.
            5 => try b.format("SELECT {s} FROM (SELECT * FROM t2 ORDER BY {s}, n, s, id){s}", .{ values, b.pick(&.{ "1", "2 DESC", "s", "id DESC" }), b.pick(&.{ "", " LIMIT 9" }) }),
            6 => try b.format("SELECT {s} FROM (SELECT s, n FROM (SELECT * FROM t2 ORDER BY n DESC, id)) LIMIT 9", .{values}),
            else => try b.format("SELECT {s} FROM t2", .{values}),
        };
        const columns = b.pick(&.{ "o", "o", "count(*)", "e", "*", "max(o)" });
        const limited = if (b.chance(1, 2)) try b.format(" WHERE o {s} {s}", .{ b.pick(&.{ "=", "<", "IS NOT" }), b.pick(&constants) }) else "";
        const given = try b.arena.alloc(SubqueryColumn, if (std.mem.eql(u8, columns, "*")) 2 else 1);
        return .{ .sql = try b.format("SELECT {s} FROM ({s}){s}", .{ columns, inner, limited }), .columns = given };
    }

    /// Whether the flaw should be here. It is in one place only.
    fn hasHere(self: *Subqueries, flaw: Flaw) bool {
        if (self.flaw != flaw or self.has_flaw or !self.builder.chance(1, 2)) return false;
        self.has_flaw = true;
        return true;
    }

    /// `wanted` is how many columns it has. null if that does not matter.
    fn select(self: *Subqueries, depth: usize, wanted: ?usize) anyerror!Made {
        const b = self.builder;
        const count: usize = if (b.chance(1, 4)) 2 + b.below(2) else 1;
        var sql: Io.Writer.Allocating = .init(b.arena);
        const out = &sql.writer;
        const first = try self.alone(depth, wanted);
        try out.writeAll(first.sql);
        const columns = try b.arena.dupe(SubqueryColumn, first.columns);
        for (1..count) |_| {
            const operator = b.pick(&.{ " UNION ALL ", " UNION ALL ", " UNION ", " INTERSECT ", " EXCEPT " });
            const other = try self.alone(depth, columns.len + @intFromBool(self.hasHere(.count)));
            try out.print("{s}{s}", .{ operator, other.sql });
            const is_all = std.mem.eql(u8, operator, " UNION ALL ");
            for (columns, 0..) |*column, i| column.is_open = column.is_open or !is_all or other.columns[i].is_open;
        }
        const has_term = self.hasHere(.term);
        if (has_term or b.chance(1, 6)) {
            try out.writeAll(" ORDER BY ");
            for (columns, 1..) |*column, i| {
                try out.print("{s}{d}{s}", .{ if (i == 1) "" else ", ", i, b.pick(&.{ "", " DESC" }) });
                column.is_open = true;
            }
            if (has_term) try out.writeAll(b.pick(&.{ ", 99", ", nope(1)", ", 0" }));
            // Inside, it depends on the order of the tables whether it is computed at all.
            const has_limit = depth == self.depth and self.hasHere(.limit);
            if (has_limit or b.chance(1, 2)) try out.print(" LIMIT {s}", .{if (has_limit) "'x'" else b.pick(&.{ "0", "1", "2", "3", "7", "2 OFFSET 1", "3 OFFSET 2", "-1 OFFSET 1" })});
        }
        return .{ .sql = sql.written(), .columns = columns };
    }

    /// One `SELECT` without an operator.
    fn alone(self: *Subqueries, depth: usize, wanted: ?usize) !Made {
        const b = self.builder;
        var sources: std.ArrayList(SubqueryColumn) = .empty;
        var from: Io.Writer.Allocating = .init(b.arena);
        const source_count: usize = if (b.chance(1, 12)) 0 else if (b.chance(1, 2)) 1 else 2 + b.below(2);
        var has_shared = false;
        for (0..source_count) |i| has_shared = try self.source(&from.writer, if (i == 0 or b.chance(1, 2)) depth else 0, i == 0, &sources) or has_shared;

        var end: Io.Writer.Allocating = .init(b.arena);
        if (source_count > 0) try end.writer.print(" FROM {s}", .{from.written()});
        if (b.chance(1, 4)) try end.writer.print(" WHERE {s}", .{try self.condition(sources.items)});
        var columns: std.ArrayList(SubqueryColumn) = .empty;
        var sql: Io.Writer.Allocating = .init(b.arena);
        try sql.writer.writeAll("SELECT ");
        if (source_count > 0 and b.chance(1, 7)) {
            try self.groupedColumns(&sql.writer, &end.writer, sources.items, wanted orelse 1 + b.below(3), &columns);
            return .{ .sql = try std.mem.concat(b.arena, u8, &.{ sql.written(), end.written() }), .columns = columns.items };
        }
        const is_distinct = b.chance(1, 8);
        if (is_distinct) try sql.writer.writeAll("DISTINCT ");
        // A name that does not exist is not one of those that a `*` gives.
        if (source_count > 0 and !has_shared and wanted == null and b.chance(1, 4) and haveOwnNames(sources.items) and self.flaw != .name and self.flaw != .rowid) {
            try sql.writer.writeAll("*");
            try columns.appendSlice(b.arena, sources.items);
        } else for (0..wanted orelse 1 + b.below(3)) |i| {
            const column = try self.resultColumn(sources.items, i, columns.items);
            try sql.writer.print("{s}{s}", .{ if (i == 0) "" else ", ", column.written });
            try columns.append(b.arena, column);
        }
        if (is_distinct) for (columns.items) |*column| {
            column.is_open = true;
        };
        return .{ .sql = try std.mem.concat(b.arena, u8, &.{ sql.written(), end.written() }), .columns = columns.items };
    }

    /// Adds an item to the `FROM`, and its columns to `columns`. Returns whether it shares a column with one before.
    fn source(self: *Subqueries, out: *Io.Writer, depth: usize, is_first: bool, columns: *std.ArrayList(SubqueryColumn)) !bool {
        const b = self.builder;
        const alias = try b.format("q{d}", .{self.source_count});
        self.source_count += 1;
        const join = if (is_first) "" else b.pick(&.{ " JOIN ", " JOIN ", ", ", " CROSS JOIN ", " LEFT JOIN ", " LEFT JOIN ", " RIGHT JOIN ", " FULL JOIN " });
        const before = columns.items.len;
        if (depth == 0 or b.chance(1, 4)) {
            const table = &tables[b.below(tables.len)];
            try out.print("{s}{s} AS {s}", .{ join, table.name, alias });
            for (table.columns) |name| try columns.append(b.arena, .{ .written = try b.format("{s}.{s}", .{ alias, name }), .name = name, .is_open = false });
        } else {
            const inner = if (self.hasHere(.beside) and !is_first) Made{ .sql = try b.format("SELECT {s} AS z", .{columns.items[0].written}), .columns = &.{.{ .written = "", .name = "z", .is_open = false }} } else try self.select(depth - 1, null);
            try out.print("{s}({s}) AS {s}", .{ join, inner.sql, alias });
            for (inner.columns) |*column| try columns.append(b.arena, .{ .written = try b.format("{s}.{s}", .{ alias, column.name }), .name = column.name, .is_open = column.is_open });
            // A `SELECT` around this one sees only what is after the last dot.
            if (self.hasHere(.name)) columns.items[before] = .{ .written = b.pick(&.{ "q99.n", "main.q0.n" }), .name = "n", .is_open = false };
            if (self.hasHere(.rowid)) columns.items[before] = .{ .written = try b.format("{s}.rowid", .{alias}), .name = "rowid", .is_open = false };
        }
        if (is_first) return false;
        const added = columns.items[before..];
        if (b.chance(1, 4)) for (added) |*column| {
            if (countNamed(columns.items[0..before], column.name) != 1 or countNamed(added, column.name) != 1) continue;
            const other = for (columns.items[0..before]) |*one| {
                if (std.mem.eql(u8, one.name, column.name)) break one;
            } else unreachable;
            if (other.is_open or column.is_open) continue;
            try out.print(" USING ({s})", .{column.name});
            return true;
        };
        const left = self.closed(columns.items[0..before]);
        const right = self.closed(added);
        if (left != null and right != null) {
            try out.print(" ON {s} {s} {s}", .{ left.?.written, b.pick(&.{ "=", "=", "IS", "<" }), right.?.written });
            if (b.chance(1, 4)) try out.print(" AND {s}", .{try self.condition(columns.items)});
        } else if (b.chance(1, 2)) try out.print(" ON {s}", .{try self.condition(added)});
        return false;
    }

    fn groupedColumns(self: *Subqueries, out: *Io.Writer, end: *Io.Writer, sources: []const SubqueryColumn, count: usize, columns: *std.ArrayList(SubqueryColumn)) !void {
        const b = self.builder;
        const key = &sources[b.below(sources.len)];
        const has_key = b.chance(2, 3);
        for (0..count) |i| {
            const of = &sources[b.below(sources.len)];
            const is_key = has_key and i == 0;
            const call = b.below(5);
            const text = if (is_key) key.written else switch (call) {
                0 => "count(*)",
                1 => try b.format("count({s})", .{of.written}),
                2 => try b.format("count(DISTINCT {s})", .{of.written}),
                3 => try b.format("min({s})", .{of.written}),
                else => try b.format("max({s})", .{of.written}),
            };
            const name = try b.format("g{d}", .{i});
            try out.print("{s}{s} AS {s}", .{ if (i == 0) "" else ", ", text, name });
            try columns.append(b.arena, .{ .written = name, .name = name, .is_open = is_key or call > 2 });
        }
        // Without a function there are still groups.
        if (has_key or count == 0) try end.print(" GROUP BY {s}", .{key.written});
        if (has_key and b.chance(1, 3)) try end.print(" HAVING count(*) {s}", .{b.pick(&.{ "> 1", "= 1", "< 3" })});
    }

    fn resultColumn(self: *Subqueries, sources: []const SubqueryColumn, index: usize, before: []const SubqueryColumn) !SubqueryColumn {
        const b = self.builder;
        if (self.hasHere(.function)) return .{ .written = "nope(1)", .name = "\"nope(1)\"", .is_open = false };
        if (sources.len > 0 and b.chance(1, 2)) {
            const from = &sources[b.below(sources.len)];
            if (b.chance(1, 2) and countNamed(before, from.name) == 0) return .{ .written = from.written, .name = from.name, .is_open = from.is_open };
            const name = try b.format("c{d}", .{index});
            return .{ .written = try b.format("{s} AS {s}", .{ from.written, name }), .name = name, .is_open = from.is_open };
        }
        const text = try self.expression(sources, 0);
        // The text of an expression is a name too. That of a name alone is not, also below a `COLLATE`, and neither is one that is there twice.
        const quoted = try b.format("\"{s}\"", .{text});
        if (b.chance(1, 4) and std.mem.findAny(u8, text, "(+|") != null and std.mem.find(u8, text, "COLLATE") == null and countNamed(before, quoted) == 0) return .{ .written = text, .name = quoted, .is_open = false };
        const name = try b.format("c{d}", .{index});
        return .{ .written = try b.format("{s} AS {s}", .{ text, name }), .name = name, .is_open = false };
    }

    /// An expression with the same answer for all values that are equal to an open one.
    fn expression(self: *Subqueries, sources: []const SubqueryColumn, depth: usize) anyerror![]const u8 {
        const b = self.builder;
        const constant = b.pick(&constants);
        const column = if (self.closed(sources)) |found| found.written else constant;
        if (depth > 1) return column;
        return switch (b.below(13)) {
            0, 1 => b.format("(+{s})", .{column}),
            2 => b.format("({s}||{s})", .{ try self.expression(sources, depth + 1), constant }),
            3 => b.format("({s} + {s})", .{ try self.expression(sources, depth + 1), constant }),
            4 => b.format("CAST({s} AS {s})", .{ try self.expression(sources, depth + 1), b.pick(&.{ "TEXT", "INT", "REAL", "BLOB", "NUMERIC" }) }),
            5 => b.format("({s} COLLATE {s})", .{ try self.expression(sources, depth + 1), b.pick(&.{ "nocase", "binary", "rtrim" }) }),
            6, 7 => b.format("typeof({s})", .{column}),
            8 => b.format("coalesce({s}, {s})", .{ column, try self.expression(sources, depth + 1) }),
            9 => b.format("CASE WHEN {s} THEN {s} ELSE {s} END", .{ try self.condition(sources), column, try self.expression(sources, depth + 1) }),
            10 => b.format("({s})", .{try self.condition(sources)}),
            else => constant,
        };
    }

    fn condition(self: *Subqueries, sources: []const SubqueryColumn) anyerror![]const u8 {
        const b = self.builder;
        const constant = b.pick(&constants);
        if (sources.len == 0) return b.format("{s} = {s}", .{ constant, b.pick(&constants) });
        const column = &sources[b.below(sources.len)];
        const other = if (self.closed(sources)) |found| found.written else constant;
        return switch (b.below(8)) {
            0 => b.format("{s} IS NULL", .{column.written}),
            1 => b.format("{s} IN ({s}, {s})", .{ column.written, constant, b.pick(&constants) }),
            2 => b.format("{s} BETWEEN {s} AND {s}", .{ column.written, constant, b.pick(&constants) }),
            3 => b.format("NOT ({s} = {s})", .{ column.written, constant }),
            4 => b.format("{s} {s} {s}", .{ other, b.pick(&.{ "=", "IS", "<>", "<=" }), try self.expression(sources, 1) }),
            else => b.format("{s} {s} {s}", .{ column.written, b.pick(&.{ "=", "=", "<>", "<", ">=", "IS NOT" }), constant }),
        };
    }

    /// One of the columns that are not open. null if there is none.
    fn closed(self: *Subqueries, columns: []const SubqueryColumn) ?*const SubqueryColumn {
        var found: ?*const SubqueryColumn = null;
        var count: usize = 0;
        for (columns) |*column| {
            if (column.is_open) continue;
            count += 1;
            if (self.builder.below(count) == 0) found = column;
        }
        return found;
    }

    fn countNamed(columns: []const SubqueryColumn, name: []const u8) usize {
        var count: usize = 0;
        for (columns) |*column| count += @intFromBool(std.mem.eql(u8, column.name, name));
        return count;
    }

    fn haveOwnNames(columns: []const SubqueryColumn) bool {
        for (columns) |*column| if (countNamed(columns, column.name) > 1) return false;
        return true;
    }
};

test "query_gen: a seed always makes the same statements with SELECTs in a FROM, and they have all forms" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const first = try generateSubqueries(arena, 1);
    try testing.expectEqualDeep(first, try generateSubqueries(arena, 1));
    try testing.expectEqual(subquery_count, first.queries.len);
    for ([_][]const u8{ "(SELECT ", " UNION ALL SELECT ", " UNION ", "SELECT DISTINCT ", " GROUP BY ", " LIMIT ", " LEFT JOIN ", " RIGHT JOIN ", " FULL JOIN ", " USING ", " WHERE ", "(SELECT * FROM (SELECT ", "abs(-9223372036854775808 " }) |part| {
        errdefer std.debug.print("part: {s}\n", .{part});
        var count: usize = 0;
        for (0..4) |seed| for ((try generateSubqueries(arena, seed)).queries) |query| {
            count += @intFromBool(std.mem.find(u8, query.sql, part) != null);
        };
        try testing.expect(count > 0);
    }
}

test "query_gen: a seed always makes the same combined statements, and they have all operators" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const first = try generateCompounds(arena, 1);
    try testing.expectEqualDeep(first, try generateCompounds(arena, 1));
    try testing.expectEqual(compound_count, first.queries.len);
    for ([_][]const u8{ " UNION ALL SELECT ", " UNION SELECT ", " INTERSECT SELECT ", " EXCEPT SELECT ", " ORDER BY ", " LIMIT " }) |part| {
        errdefer std.debug.print("part: {s}\n", .{part});
        var count: usize = 0;
        for (first.queries) |query| count += @intFromBool(std.mem.find(u8, query.sql, part) != null);
        try testing.expect(count > compound_count / 10);
    }
}

test "query_gen: a seed always makes the same statements for indexes, and only the NOT INDEXED is different without them" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const first = try generateIndexed(arena, 1);
    try testing.expectEqualDeep(first, try generateIndexed(arena, 1));
    try testing.expectEqual(indexed_count, first.queries.len);
    for (first.queries) |query| try testing.expectEqualStrings(query.sql, try std.mem.replaceOwned(u8, arena, query.without_index.?, " NOT INDEXED", ""));
}

test "query_gen: a seed always makes the same statements for ranges, and each has one" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const first = try generateRanges(arena, 1);
    try testing.expectEqualDeep(first, try generateRanges(arena, 1));
    try testing.expectEqual(range_count, first.queries.len);
    for (first.queries) |query| {
        try testing.expectEqualStrings(query.sql, try std.mem.replaceOwned(u8, arena, query.without_index.?, " NOT INDEXED", ""));
        try testing.expect(std.mem.findAny(u8, query.sql, "<>") != null or std.mem.find(u8, query.sql, "BETWEEN") != null);
    }
}

test "query_gen: a seed always makes the same joins by indexes, of both kinds of tables" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var hidden: usize = 0;
    for (0..4) |seed| {
        const first = try generateIndexedJoins(arena, seed);
        try testing.expectEqualDeep(first, try generateIndexedJoins(arena, seed));
        try testing.expectEqual(indexed_join_count, first.queries.len);
        for (first.queries) |query| {
            const without = query.without_index.?;
            try testing.expectEqual(query.table_count, std.mem.count(u8, without, " NOT INDEXED"));
            hidden += @intFromBool(std.mem.find(u8, without, " OR 0)") != null);
        }
    }
    try testing.expect(hidden > 0 and hidden < 4 * indexed_join_count);
}

test "query_gen: a seed always makes the same statements for WITHOUT ROWID tables, and some have a NOT INDEXED" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const first = try generateKeyed(arena, 1);
    try testing.expectEqualDeep(first, try generateKeyed(arena, 1));
    try testing.expectEqual(keyed_count, first.queries.len);
    try testing.expectEqual(2, std.mem.count(u8, first.setup, " WITHOUT ROWID;"));
    var not_indexed: usize = 0;
    for (first.queries) |query| {
        not_indexed += @intFromBool(std.mem.find(u8, query.sql, " NOT INDEXED") != null);
        try testing.expect(std.mem.find(u8, query.without_index.?, " OR 0)") != null);
        try testing.expect(std.mem.find(u8, query.sql, "rowid") == null);
    }
    try testing.expect(not_indexed > 0 and not_indexed < keyed_count / 2);
}
