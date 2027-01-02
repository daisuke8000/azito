//! Runs `SELECT` statements on any number of tables, or on no table, and gives the rows one by one with the
//! answers of sqlite3 3.55. `Database.query` and `Database.prepare` start here.
//!
//! `scan.zig` finds the rows for which the `WHERE` is true. What is made of them, which is the groups, the `DISTINCT`, the
//! `ORDER BY`, the `LIMIT`, and the columns, is here, and does not depend on where the rows come from.
//! Everything below is about one `SELECT`. `compound.zig` combines the rows of several with `UNION ALL`, `UNION`, `INTERSECT`, or `EXCEPT`. A `SELECT` in a `FROM` counts as a table, or its own tables take its place. `subquery.zig` tells more about that.
//!
//! The table is read from its first row to its last, with the same cursor as in `database.zig`. Of
//! each row, only the values that the expressions need are read. If those are all at the start of
//! the row, the overflow pages of a long value after them are not read either.
//!
//! If the `WHERE` lets only some rowids through, as in `rowid = 5`, `rowid IN (1, 9)`, or `rowid > 7`, each range of
//! them is looked for in the tree, and no other row is read. `rowid_range.zig` tells which conditions do this. The
//! others are computed only for the rows that are read, so a mistake or damage in another row is not noticed.
//!
//! If the `WHERE` compares columns with constants, as in `a = 1 AND b IN (2, 3)`, `a IS NULL`, or `a = 1 AND b > 5`, an index that starts
//! with these columns tells which rows of their table are read. `index_search.zig` tells when that is so. It is not done for a table with `NOT INDEXED`,
//! and if the conditions list the rowids. If they give a range of rowids, an index is used only for an `=`, `IS`, or `IN`, and not for a range alone. The rowids are all found before the first row of the table is read, and the rows are read in the order of the table, so the
//! answer is the same as without the index. If there is no room for the pages of the index, or for what the statement holds, it runs again without it.
//! A rowid in the index that the table does not have gives `error.Corrupt`.
//!
//! If that index has every column that the statement needs, in any part of it, no page of the table is read. The rowid is in every index. The values come from the
//! items of the index, and the rows still come in the order of the table. Then nobody notices damage in the table, or a row that is missing there, as in sqlite3. An index that the
//! conditions are not looked for in is read in the place of the table only for its order, as told below.
//!
//! All of this is the same for a `WITHOUT ROWID` table, with the primary key in the place of the rowid. Its rows are in the order of the primary key, so conditions on
//! the first columns of that are looked for in the table itself, also with `NOT INDEXED`.
//!
//! With several tables, each of them can have such an index. An `=` or `IS` can also compare a column with a value of the tables before, as in `a JOIN b ON a.k = b.k`. Then the index is searched
//! again for each of their rows. A value that is refused, or that too many rows have, is not looked for, and the whole table is read for that one row. No index is used in a statement with a `RIGHT` or
//! `FULL JOIN`.
//!
//! If such a comparison is about a column that no index helps with, the table is read only once, and its rows are kept in memory to be found by their values. `scan.zig` tells when. This is not done for a
//! table with `NOT INDEXED`, and in a statement with a `RIGHT` or `FULL JOIN`. Without room for the rows, the table is read for each row of the tables before it. The rows, their order, and what is
//! refused are the same either way: the other conditions are computed only for a row that has the value.
//!
//! If a condition compares the rowid of a table with a value of the tables before it, as in `a JOIN b ON a.k = b.rowid`, only the row with that rowid
//! is looked for. This is so with `=` and `IS`, and also in the `ON` of a `LEFT JOIN`.
//!
//! With several tables, each row is made of one row of each table. All rows of the second table, or those that are looked for, are joined with each row of the first one, and so
//! on. If all tables are joined with `,`, `JOIN`, or `INNER JOIN`, `join_order.zig` chooses which one is the first, so that as few tables as possible are read as a whole. Otherwise that is
//! the written order, and also if that is as good, or if a condition has a function, a `LIKE`, or a `GLOB`. The order changes nothing about what the names and a `*` stand for.
//! The conditions of an `ON` count as part of the `WHERE`, after those that are written there, and each one is computed as soon as all the
//! tables that it needs are at a row. So nothing of a later table is read if the conditions leave out every row of the earlier ones.
//! A `USING` or a `NATURAL JOIN` counts as an `ON` that compares each column with the first one of the same name.
//!
//! The `ON` of a `LEFT JOIN` leaves out no row of the tables before it. It tells which rows of its own table match, and if there is none, all
//! values of that table are NULL, also the rowid. The `WHERE` is computed after that. `conditions.zig` tells when such a join is the same as one
//! without the `LEFT`. Only then can the `WHERE` limit which rows of its table are read, by their rowids or with an index. Otherwise, only its `ON` can.
//!
//! The `ON` of a `RIGHT JOIN` leaves out no row of its own table. Those that matched no row of the tables before it are given after all other rows,
//! with NULLs in the place of those tables. For this, its table is read once more. A `FULL JOIN` does that and what a `LEFT JOIN` does. If a `USING`
//! or a `NATURAL JOIN` shares a column, the name alone has the value of the side that has a row. If there is such a join, and `conditions.zig` does not
//! find that it is the same as another one, all rows of each table are read, whatever the conditions say about the rowids.
//!
//! If there is one table and no `GROUP BY` or aggregate function, an index can have the order of the `ORDER BY`, or exactly the reverse of it. Then nothing is sorted: its items are
//! read from that end, and only until there are as many rows as the `LIMIT` lets through. The columns are not computed for the rows that an `OFFSET` skips. If the conditions are looked
//! for in an index, only the order of the items that are found counts. If the table is needed too, this is done only with a `LIMIT`, because finding each row on its own takes more pages than
//! sorting all of them. For the same reason, it starts again and sorts after all if the `LIMIT` is large, or if too many pages were read before there are enough rows.
//! `index_search.zig` tells which order an index has, and `scan.zig` how many pages are too many. With a `DISTINCT`, each term has to be a column of the result too. The primary key of
//! a `WITHOUT ROWID` table is such an index, and needs no `LIMIT`. Equal rows come in the order of the index, which is another one than that of the table.
//!
//! These rows are also all found before the first one is given. So if the statement is refused, for whatever reason but damage, it can start again and sort, and then it is refused
//! only for what it would be without the index.
//!
//! If the tables are read in another order than the written one, all rows are found before the first one is given too, or as many as a `LIMIT` lets through. They take no more memory than what a statement can hold.
//! If the statement is refused, for whatever reason but damage or a failed read, it starts again with the written order, and only what that one refuses counts. That is so for a lack of memory too, because
//! the written order does not have to hold these rows. The same is done if a `sum` of integers could be too large
//! in one order but not in another one. Starting again after some rows were given would not do, because the other order does not tell which ones these were.
//!
//! For any other `ORDER BY`, all rows are read before the first one is given, and sorted in memory. With a
//! `LIMIT`, only as many rows as that and the `OFFSET` let through are held at a time, and the columns
//! are not computed for a row that is already known not to be one of them. If the first term is the
//! rowid, nothing is sorted: the table is read in that order, or from its last row to its first. The
//! other terms do not matter then, because no two rows have the same rowid. With several tables, the second term has to be the rowid of the
//! second table that is read, and so on.
//!
//! For a `DISTINCT`, the columns of every row are computed, and those of each different row are kept in memory.
//! Two rows are the same if all their values are, each compared as an `ORDER BY` of that column does. The first
//! one that is read is given. A row that was there before does not count for the `OFFSET` and `LIMIT`, and the
//! terms of the `ORDER BY` are not computed for it.
//!
//! If nothing is sorted, nothing is read or computed after the last row that a `LIMIT` lets through, so a
//! mistake or damage after that row is not noticed. For the rows that an `OFFSET` skips, only the
//! conditions are computed, unless there is a `DISTINCT`.
//!
//! With an aggregate function in a column, there is one row for all rows that the conditions keep, even if there are
//! none. All of the functions are computed, also those of the `ORDER BY`, which changes nothing else, and those of a
//! row that the `OFFSET` skips. The columns of the tables that are outside of these functions have the values of one
//! row, or NULL if there is none. That is the first row, or if there is a `min` or `max`, the first one that has its
//! result, or the last row if that is NULL. Of several, the last `min` or `max` counts. With an index, the first row is the first one in its order. If there is one table and the only function is the
//! `min` or `max` of its rowid, only the first or the last row is read, unless there is a `HAVING` or the conditions list
//! the rowids, as in `rowid IN (1, 9)`. If it is that of another column, and an index has the order of that one as for an `ORDER BY` with a `LIMIT`, only the first row that is not NULL
//! is read from its end. That is not done beside a `HAVING` either.
//!
//! With a `GROUP BY`, there is such a row for each group of rows that are the same in all its terms, each compared as an
//! `ORDER BY` of that term does. All rows are read before the first group is given, and what is known of each group is
//! kept in memory, but not its rows. The groups come in the order of the terms, or if the `ORDER BY` has as many terms, in
//! its directions, so nothing more is sorted if it has the same terms. A `DISTINCT`, an `ORDER BY`, and a `LIMIT` see the
//! groups as they see rows without a `GROUP BY`. A mistake in the argument of a function is noticed only when its group is
//! needed. If there is one table and a term is its rowid, each row is a group of its own. Then nothing is kept, and only one row more than needed
//! is read.
//!
//! If a column of the result is a term of the `GROUP BY` too, it has the value of the first row of the group, also beside a
//! `min` or `max`, unless it is only the name of a column of one table.
//!
//! A `HAVING` is computed for each group. But those of its conditions that only compare terms of the `GROUP BY` count as part
//! of the `WHERE`, so they leave out rows before there are groups. `having.zig` tells which ones these are.
//!
//! A variable counts as a constant whose value is known only when the statement runs. sqlite3 answers a few statements
//! in another way if a number is written in the place of the variable, and this does the same. `ORDER BY ?1` sorts by
//! the value and not by the column with that number, `?1 OR x` computes `x` even if the value is 1, and `-?1` is 0.0
//! and not -0.0 if the value is 0.0.
//!
//! These are refused with `error.Unsupported`: joins in parentheses, subqueries anywhere but in a `FROM`, `INDEXED BY`, tables that `Database.table` refuses so, files
//! whose text is UTF-16, and what `sql_select`, `resolve`, and `evaluate` refuse so. In UTF-16, sqlite3 puts some
//! texts in another order.
//!
//! So that a statement cannot use up the memory, a text that is longer than `max_len` is refused, and one with more parts than
//! `resolve.max_parts`. sqlite3 answers some of these. The limits for the depth of an expression, the columns, the terms, and
//! the aggregate functions are the ones that sqlite3 has by default. If the values that are computed for one row and
//! everything that is kept in memory from one row to the next take more than `Database.Options.max_held` together, the statement is
//! refused with `error.TooBig`, where sqlite3 has a limit only for each value alone. The rows of a joined table that are kept to find them count too, but if they are the reason, the statement runs again without keeping them. What is read from the table adds to that limit,
//! so the rows of a large table can still be sorted and grouped. Each row of a table adds to it once, when it is first needed, and not again for
//! each row of another table that it is joined with, so a few small tables cannot use up the memory either.
//!
//! sqlite3 can use an index where none is used here, or another one, and it reads the rows in the order of the index. This can be seen in these ways:
//!
//! * sqlite3 promises no order without an `ORDER BY`, or for rows that are equal in all its terms. If
//!   it uses an index, its order can differ, and then a `LIMIT` or `OFFSET` can choose other rows.
//! * Rows that are the same for a `DISTINCT` can still look different, such as 1 and 1.0, or `a` and `A` with
//!   `NOCASE`. sqlite3 gives the first one that it reads, and with an index, or if it reads the table from its
//!   end to sort by the primary key of a `WITHOUT ROWID` table, that can be another one.
//! * Beside an aggregate function, the first row can be another one for the same reason. The sum of real numbers can
//!   depend on their order too. For a `min` or `max` alone, sqlite3 can read only one end of an index where
//!   that is not done here, and then it does not notice what would be refused in the other rows.
//! * If an index or the primary key of a `WITHOUT ROWID` table already brings the rows of each group together, sqlite3
//!   gives the groups in that order, and each one before it reads the rest of the table. Then a `LIMIT` can choose other
//!   groups, and the groups before a row that is refused are given. Here the statement is refused before its first row.
//! * If an index, the primary key of a `WITHOUT ROWID` table, or a condition such as `a = 1` already
//!   gives the order of the `ORDER BY`, sqlite3 sorts nothing. Then it gives the rows before one that is
//!   refused, and with a `LIMIT` it does not get to the later ones. Here the statement is refused before
//!   its first row, also if the order of an index is used. Only what is refused in the rows after the last one that is needed is not noticed then.
//! * With an index, sqlite3 can skip rows without computing anything from them. If that index is not used here, a condition before the
//!   one that uses the index is computed for those rows too, and can be refused. sqlite3 also computes the value that it looks for in the
//!   index before the first row, and refuses it even if there are no rows. Here the index is not used then, and the value is computed only for a row that needs
//!   it. The other way round, sqlite3
//!   uses only one condition for each end of a range, of rowids or in an index, and here all of them count. So of
//!   `rowid < 5 AND rowid < 3`, only sqlite3 computes the other conditions for the row 3. For an `OR` that has
//!   more than `rowid = value` in it, sqlite3 can read the whole table, or look for the rows of one side after the
//!   other. Then it computes the values of each side, even if no row needs them, and those of the conditions beside
//!   the `OR` only for the rows that it finds. Here the values in the `OR` are computed only for a row that needs
//!   them.
//! * Where the rows of a joined table are kept here, sqlite3 makes an index for the statement. It leaves out rows for which a condition on this table alone is false, so it computes that one for every row.
//!   Here it is computed only for the rows that are found. And rows with the same value can come in another order, because the other columns are in that index too.
//! * Without a `CROSS JOIN`, sqlite3 can read the tables in another order than the one that is used here. So the order of the rows can be another one, with
//!   all that depends on it, such as a `group_concat` or the last digits of a sum of real numbers. A condition can be computed for rows for which it is not computed here, or the other way round. So can a column
//!   beside an `ORDER BY` with a `LIMIT`, because that is not computed for a row after which enough others have come already.
//! * sqlite3 leaves out a `LEFT JOIN` if nothing but its `ON` uses its table, and there is a `DISTINCT` or the `ON` uses a unique index or the
//!   rowid to find at most one row. Then its `ON` is not computed, and here it can be refused.
//! * Beside a `RIGHT` or `FULL JOIN`, sqlite3 looks for rowids too. Then it computes the value that the rowid is compared with before it reads the
//!   table, and can refuse it even if the table has no rows. Here it is computed for each row, like any other condition.
//!
//! * If a range or a list, as in `b.rowid > a.k` or `b.k IN (a.k, 1)`, needs a value of a table before, sqlite3 looks for these rows too. Then it
//!   computes that value even if the table has no rows. Here all rows are read, and it is computed for each of them.
//!
//! * If a `SELECT` in the `FROM` is joined and its rows are kept here, each of its columns that is needed is computed for every row. sqlite3 can put its tables in its place, and then computes the column only for the rows that match.
//!   Where several tables or `SELECT`s are in the `FROM`, sqlite3 can also find the rows of another one first, and if there are none, it does not notice what is refused in the rest.
//! * sqlite3 takes a name in double quotes that nothing has for a text, depending on how it was built. If more than four columns of a `SELECT` in the `FROM` have the same name, the numbers that it puts after them are random.
//!
//! sqlite3 also changes some conditions before it starts. After `a = 1`, it can put the 1 in the place
//! of `a` in the other conditions, and it knows that the rowid is never NULL. After `a.rowid = b.rowid`, it can use what limits one of them for the other. If no column is left in a
//! condition, it computes that one before the first row. Here it is computed in its place, so it can be
//! refused in a statement that sqlite3 answers, or the other way round. The rows are the same.
//!
//! Without a `GROUP BY` or an aggregate function in a column, one in the `ORDER BY` is refused even if a condition such as
//! `rowid = 1` lets only one row through. sqlite3 does not look at the order then.
//!
//! Of several mistakes in one statement, sqlite3 can name another one.

const std = @import("std");
const Allocator = std.mem.Allocator;
const aggregate = @import("aggregate.zig");
const Collation = @import("compare.zig").Collation;
const compound = @import("compound.zig");
const Conditions = @import("conditions.zig").Conditions;
const convert = @import("convert.zig");
const Database = @import("database.zig").Database;
const Definition = @import("create_table.zig").Definition;
const distinct = @import("distinct.zig");
const Entry = @import("schema.zig").Entry;
const evaluate = @import("evaluate.zig");
const Expression = @import("evaluate.zig").Expression;
const FaultStorage = @import("fault_storage.zig").FaultStorage;
const Fixture = @import("database_fixture.zig").Fixture;
const having_conditions = @import("having.zig");
const header_reader = @import("header.zig");
const index_search = @import("index_search.zig");
const Index = @import("table_index.zig").Index;
const join_order = @import("join_order.zig");
const Needs = @import("scan.zig").Needs;
const record = @import("record.zig");
const resolve = @import("resolve.zig");
const rowid_range = @import("rowid_range.zig");
const scan = @import("scan.zig");
const sort = @import("sort.zig");
const sql_select = @import("sql_select.zig");
const Statement = @import("database.zig").Statement;
const Storage = @import("storage.zig").Storage;
const subquery = @import("subquery.zig");
const tree_fixture = @import("tree_fixture.zig");
const Value = @import("database.zig").Value;
const testing = std.testing;

/// The length in bytes of the longest text of a statement. A tree takes hundreds of times the memory of its text, so sqlite3's
/// default limit of 1,000,000,000 bytes would be of no use here.
pub const max_len = 1_000_000;

/// The reasons to refuse the text of a statement.
pub const ReadError = sql_select.Error || error{
    /// The text is longer than `max_len`.
    StatementTooLong,
    /// There is no statement in the text, or there is more than one.
    NotOneStatement,
};

/// The reasons to refuse a statement before any row is read. sqlite3 refuses it even if there are no
/// rows.
pub const PrepareError = ReadError || PlanError;

/// The reasons to refuse a statement for the tables that there are.
pub const PlanError = resolve.Error || evaluate.PrepareError;

/// Reads the only statement of `sql`. The result is owned by `arena` and does not point into `sql`.
pub fn read(arena: Allocator, sql: []const u8) ReadError!sql_select.Select {
    if (sql.len > max_len) return error.StatementTooLong;
    var reader: sql_select.Reader = .init(arena, try arena.dupe(u8, sql));
    const select = try reader.next() orelse return error.NotOneStatement;
    if (try reader.next() != null) return error.NotOneStatement;
    return select;
}

/// How to answer a statement on certain tables. Its expressions can be computed. It knows nothing about the pages of
/// the file. It can be used any number of times, and does not change.
///
/// For a statement that combines several `SELECT`s, this is the plan of the first one, and `combination` has the rest.
pub const Plan = struct {
    /// Owns everything here.
    arena: std.heap.ArenaAllocator,
    /// Which rows there are, and what is read from each before it is known that it is one of them.
    source: scan.Plan,
    /// What the rows are sorted by, unless `source` gives them in this order. Empty if they are given in the order in which they are read.
    keys: []const Expression,
    /// How to compare each of `keys`.
    key_terms: []const sort.Term,
    /// One for each column of the result.
    columns: []const Expression,
    /// How to compare each of `columns` to find the rows that are the same. null if there is no `DISTINCT`.
    distinct_collations: ?[]const Collation,
    /// What `keys` need besides what was read before. With a `DISTINCT`, that includes what `columns` need.
    key_needs: Needs,
    /// What `columns` need besides what was read before. Without a `DISTINCT`, that includes what `keys` need.
    column_needs: Needs,
    /// How to make groups of the rows, if there is a `GROUP BY` or an aggregate function. Then `keys` and `columns` are computed
    /// once for each group, from the values of `Aggregation.sources`, and `key_needs` and `column_needs` are empty.
    aggregation: ?Aggregation,
    limit: ?Limit,
    /// For each of `source.tables`, the place where it is written, counting from 0. null if they are in the written order.
    order: ?[]const usize,
    /// For the plan with the written order, the one for the same statement with another order, if fewer tables are read from first to last with that.
    reordered: ?*Plan = null,
    /// Whether there was too little memory to find out if there is such an order, or for `reordered`. Then that is null, and another `init` can give a better plan.
    lacks_memory: bool = false,
    /// What comes after the first `SELECT` of a statement that combines several.
    combination: ?*compound.Combination = null,
    /// What `column_needs` has for each of `columns` alone. null if there is not one table, or if the columns are not the last thing that is computed of a row.
    needs_of_each: ?[]const Needs = null,
    /// Whether sqlite3 sorts the only row that there is without a table, and computes all columns for that.
    sorts_one_row: bool,
    /// How many parts the expressions have, as `resolve.max_parts` counts them.
    part_count: usize,
    /// Every `SELECT` in a `FROM` of the statement, with its plan. Only the plan of the statement itself has them, and the others point into them.
    subqueries: ?*subquery.Set = null,

    /// Neither of these needs a value of a row.
    pub const Limit = struct {
        count: Expression,
        /// null if it is not given.
        offset: ?Expression,

        /// Prepares what `resolved` stands for. The result points into `variables`.
        pub fn init(preparer: *evaluate.Preparer, resolved: *const resolve.Query.Limit) evaluate.PrepareError!Limit {
            return .{
                .count = try preparer.prepare(&resolved.count),
                .offset = if (resolved.offset) |*offset| try preparer.prepare(offset) else null,
            };
        }

        /// Computes which rows are given. `memory` can be reset after this.
        pub fn window(self: *const Limit, memory: *evaluate.Memory) Rows.Error!Window {
            const count = try integer(memory, &self.count);
            // Below zero, there is no limit. If it is 0, sqlite3 does not compute the offset.
            if (count == 0) return .{ .remaining = 0 };
            // Below zero, nothing is skipped.
            const offset = if (self.offset) |*offset| try integer(memory, offset) else 0;
            return .{ .remaining = std.math.cast(u64, count), .to_skip = @max(0, offset) };
        }

        /// Takes the same values as an `INTEGER PRIMARY KEY` does, except NULL.
        fn integer(memory: *evaluate.Memory, expression: *const Expression) Rows.Error!i64 {
            const value = try evaluate.evaluate(memory, expression, &.{});
            // Other columns keep -0.0 as a real number. The text `-0.0` is refused here too.
            if (value == .real and value.real == 0) return 0;
            return switch (try convert.applyAffinity(memory.uncounted(), value, .integer)) {
                .integer => |found| found,
                .null, .real, .text, .blob => error.DatatypeMismatch,
            };
        }
    };

    /// Which of the rows are given, by their position.
    pub const Window = struct {
        /// How many rows to give. null if there is no limit.
        remaining: ?u64 = null,
        /// How many rows to skip before that.
        to_skip: u64 = 0,

        /// How many rows have to be found before the first one is given, if all of them are sorted. null if that is every row.
        pub fn end(self: Window) ?u64 {
            // Both come from an `i64`, so the sum fits.
            return if (self.remaining) |count| count + self.to_skip else null;
        }
    };

    /// Finds the table and columns of `select` in `entries`, which are all rows of `sqlite_schema`.
    /// `variables` has the value of each variable of `select`, and these can change later. The result points into
    /// all three. Call `deinit` when done with it.
    pub fn init(gpa: Allocator, select: *const sql_select.Select, entries: []const Entry, variables: []const record.Value) PlanError!Plan {
        const subqueries = try subquery.Set.create(gpa, select, entries, variables) orelse return initInner(gpa, select, .{ .entries = entries }, variables, .{});
        errdefer subqueries.destroy();
        var plan: Plan = try .initInner(gpa, select, .{ .entries = entries, .subqueries = subqueries }, variables, .{});
        errdefer plan.deinit();
        try subqueries.planAll(entries, variables);
        plan.subqueries = subqueries;
        return plan;
    }

    /// Like `init`, but the result does not own what `scope` has. `demand` is what the `SELECT` around this one asks for.
    pub fn initInner(gpa: Allocator, select: *const sql_select.Select, scope: resolve.Scope, variables: []const record.Value, demand: subquery.Demand) PlanError!Plan {
        return if (select.rest.len > 0) compound.Combination.plan(gpa, select, scope, variables, demand) else initAlone(gpa, select, scope, variables, demand);
    }

    /// Like `initInner` for a statement that is one `SELECT`, or for one of several that are combined.
    pub fn initAlone(gpa: Allocator, select: *const sql_select.Select, scope: resolve.Scope, variables: []const record.Value, demand: subquery.Demand) PlanError!Plan {
        // This one is always needed, because what it refuses is what counts.
        var better_order: ?[]const usize = null;
        var plan: Plan = try .initInOrder(gpa, select, scope, variables, demand, null, &better_order);
        errdefer plan.deinit();
        const order = better_order orelse return plan;
        defer gpa.free(order);
        plan.reordered = reorder(gpa, select, scope, variables, demand, order) catch |err| switch (err) {
            // The statement can run without it. If there is too little memory for that too, it is refused then.
            error.OutOfMemory => {
                plan.lacks_memory = true;
                return plan;
            },
            else => |e| return e,
        };
        return plan;
    }

    /// Whether another `init` can give a better plan, for any of the `SELECT`s.
    pub fn canImprove(self: *const Plan) bool {
        if (self.lacks_memory) return true;
        if (self.subqueries) |subqueries| if (subqueries.canImprove()) return true;
        const combination = self.combination orelse return false;
        for (combination.parts) |*part| if (part.plan.lacks_memory) return true;
        return false;
    }

    /// The plan to start with.
    pub fn preferred(self: *const Plan) *const Plan {
        return self.reordered orelse self;
    }

    /// Frees `reordered`, so that there is more memory for the written order.
    fn dropReordered(self: *Plan) void {
        self.freeReordered();
        self.lacks_memory = true;
    }

    fn freeReordered(self: *Plan) void {
        const reordered = self.reordered orelse return;
        reordered.deinit();
        self.arena.child_allocator.destroy(reordered);
        self.reordered = null;
    }

    /// Makes `reordered`. The arguments are those of `initInOrder`.
    fn reorder(gpa: Allocator, select: *const sql_select.Select, scope: resolve.Scope, variables: []const record.Value, demand: subquery.Demand, order: []const usize) PlanError!*Plan {
        const reordered = try gpa.create(Plan);
        errdefer gpa.destroy(reordered);
        reordered.* = try .initInOrder(gpa, select, scope, variables, demand, order, null);
        return reordered;
    }

    /// Like `initAlone`, for one order of the tables. `order` is as for `resolve.resolveInOrder`. `better` can be given only with the written order. It is set to the one that
    /// `join_order.choose` finds, and the caller frees that with `gpa`. Nothing of it is in the result, so that this needs no more memory than without it.
    fn initInOrder(gpa: Allocator, select: *const sql_select.Select, scope: resolve.Scope, variables: []const record.Value, demand: subquery.Demand, order: ?[]const usize, better: ?*?[]const usize) PlanError!Plan {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();
        const own_order = if (order) |given| try arena.dupe(usize, given) else null;

        // In the arena, because the calls of aggregate functions point into it.
        const query = try arena.create(resolve.Query);
        query.* = try resolve.resolveInOrder(arena, select, scope, order);
        // The names in the statement are known here, so a mistake in them is found first.
        const definitions = try arena.alloc(*const Definition, query.tables.len);
        for (definitions, query.tables) |*definition, *table| {
            definition.* = table.definition;
            if (table.definition.hasGenerated()) return error.Unsupported;
            // sqlite3 refuses the statement if it cannot use the index, and that is not known here.
            if (table.index == .only) return error.Unsupported;
        }

        const is_grouped = query.group_by.len > 0;
        const is_aggregated = is_grouped or for (query.columns) |*column| {
            if (column.has_aggregate) break true;
        } else false;
        try demand.addConditions(arena, query, definitions, variables, is_aggregated);

        var preparer: evaluate.Preparer = .{ .arena = arena, .definitions = definitions, .variables = variables };
        // For what is computed from a group.
        var aggregates: evaluate.Aggregates = .{ .arguments = &preparer };
        var results: evaluate.Preparer = .{ .arena = arena, .definitions = definitions, .variables = variables, .aggregates = &aggregates };
        const computed = if (is_aggregated) &results else &preparer;
        // For what is not computed. It can still have a mistake or an aggregate function, but no value is read for it.
        var unused = computed.*;

        var conditions: Conditions = try .init(arena, query);
        // The other order has the same conditions.
        if (better != null) try subquery.pushConditions(arena, query, definitions, &conditions, is_aggregated, &demand);
        const having: ?*const resolve.Expression = if (query.having) |*all| having: {
            // Without a `GROUP BY`, sqlite3 leaves even a constant where it is.
            if (!is_grouped) break :having all;
            const divided = try having_conditions.divide(arena, all, try binaryTerms(arena, query.group_by, &unused), definitions);
            for (divided.moved) |condition| try conditions.add(arena, condition);
            break :having divided.rest;
        } else null;
        const indexes = try usableIndexes(arena, query);
        const prepared_conditions: scan.Conditions = try .init(arena, &preparer, &conditions, indexes, try holdableTables(arena, query));
        const condition_value_count = preparer.columns.items.len;
        const grouping: ?Grouping = if (is_grouped) try .init(arena, query, &preparer) else null;
        const group_value_count = preparer.columns.items.len;

        const columns = try arena.alloc(Expression, query.columns.len);
        // A row that is the only one is the same as no other, but the collations have to be there.
        const is_distinct = query.is_distinct and (is_grouped or !is_aggregated);
        const distinct_collations = try arena.alloc(Collation, query.columns.len);
        const column_keys = try columnKeys(arena, query);
        // With a `DISTINCT`, the columns are computed before the keys, so the values for them are read first. The order also
        // decides which `min` or `max` is the last one: those of the `ORDER BY` come after those of the columns, and then those of
        // the `HAVING`.
        const has_columns_first = query.is_distinct or is_aggregated;
        if (has_columns_first) for (columns, distinct_collations, column_keys, query.columns) |*prepared, *collation, key, *column| {
            const chosen = if (key == null) computed else &unused;
            if (query.is_distinct) {
                const term = try chosen.prepareTerm(&column.expression, true);
                prepared.* = term.expression;
                collation.* = term.collation;
            } else prepared.* = try chosen.prepare(&column.expression);
            if (key) |index| prepared.* = .{ .column = try results.placeOf(.{ .key = index }) };
        };
        const distinct_value_count = preparer.columns.items.len;

        const order_by = query.order_by;
        // A `RIGHT JOIN` gives the rows that never matched after all others.
        const has_table_order = !is_aggregated and conditions.last_right == null and hasTableOrder(query);
        const is_sorted = order_by.len > 0 and if (grouping) |*one|
            !one.is_ordered
        else
            // Without a table, or with only one group, there is only one row.
            !is_aggregated and query.tables.len > 0 and !has_table_order;
        const keys = try arena.alloc(Expression, order_by.len);
        const key_terms = try arena.alloc(sort.Term, order_by.len);
        for (keys, key_terms, order_by) |*key, *term, *resolved| {
            const prepared = try (if (is_sorted) computed else &unused).prepareTerm(&resolved.expression, is_sorted);
            key.* = prepared.expression;
            term.* = .{ .collation = prepared.collation, .is_descending = resolved.is_descending, .nulls = resolved.nulls };
        }
        const key_value_count = preparer.columns.items.len;

        var places_of_each: ?[][]const usize = null;
        if (!has_columns_first) {
            if (demand.used != null and query.tables.len == 1) places_of_each = try arena.alloc([]const usize, columns.len);
            for (columns, query.columns, 0..) |*prepared, *column, i| {
                if (places_of_each) |places| places[i] = &.{};
                // As in sqlite3, a column in the `ORDER BY` is computed even if nothing is sorted.
                const is_ordered_by = for (query.order_by) |*term| {
                    if (term.column == i) break true;
                } else false;
                if (demand.used) |flags| if (!flags[i] and !is_ordered_by) {
                    _ = unused.prepareTerm(&column.expression, false) catch |err| if (err != error.UnknownCollation or !demand.is_later) return err;
                    prepared.* = .{ .constant = .null };
                    continue;
                };
                var uses: std.ArrayList(usize) = .empty;
                if (places_of_each != null) preparer.uses = &uses;
                defer preparer.uses = null;
                prepared.* = try preparer.prepare(&column.expression);
                // A name can be written more than once, but each value is read only once.
                if (places_of_each) |places| places[i] = withoutRepeats(uses.items);
            }
        }
        const aggregation: ?Aggregation = if (is_aggregated) aggregation: {
            const prepared = if (having) |condition| try results.prepare(condition) else null;
            if (aggregates.refusal) |err| return err;
            break :aggregation try .init(arena, aggregates.calls.items, &results, &preparer, group_value_count, grouping, prepared, if (prepared_conditions.by_table.len > 0) prepared_conditions.by_table[0].searches else &.{});
        } else null;
        const limit: ?Limit = if (query.limit) |*limit| try .init(&preparer, limit) else null;

        const source_tables = try arena.alloc(scan.Plan.Table, query.tables.len);
        for (source_tables, query.tables, 0..) |*source_table, *table, i| source_table.* = .{
            .entry = table.entry,
            .subquery = table.subquery,
            .is_backward = if (aggregation) |*one| one.is_backward else has_table_order and i < order_by.len and order_by[i].is_descending,
        };

        const sources = preparer.columns.items;
        for (query.tables) |*table| if (table.subquery) |inner| {
            inner.is_read = true;
        };
        for ([_][]const evaluate.Source{ sources, results.columns.items }) |part| for (part) |one| switch (one) {
            .column => |column| if (query.tables[column.table].subquery) |inner| inner.use(column.index),
            .rowid, .aggregate, .key => {},
        };
        const wanted_order: ?index_search.Order = if (query.tables.len != 1)
            null
        else if (aggregation) |*one|
            try one.wantedOrder(arena)
        else if (is_sorted)
            try wantedOrder(arena, query, key_terms)
        else
            null;
        var lacks_memory = false;
        if (better) |found| found.* = join_order.choose(gpa, query, &conditions, definitions, variables, indexes) catch |err| switch (err) {
            // As in `init`, the written order needs none of this.
            error.OutOfMemory => none: {
                lacks_memory = true;
                break :none null;
            },
            else => |e| return e,
        };
        errdefer if (better) |found| if (found.*) |list| gpa.free(list);
        const source: scan.Plan = try .init(arena, source_tables, prepared_conditions, &.{ sources, results.columns.items }, sources.len, wanted_order);
        const key_needs: Needs = if (is_aggregated) .none else try .init(arena, definitions, sources, distinct_value_count, key_value_count, .keys);
        const column_start, const column_end = if (is_distinct) .{ condition_value_count, distinct_value_count } else .{ key_value_count, sources.len };
        const column_needs: Needs = if (is_aggregated) .none else try .init(arena, definitions, sources, column_start, column_end, .columns);
        const needs_of_each: ?[]Needs = if (places_of_each) |all| each: {
            const each = try arena.alloc(Needs, all.len);
            for (each, all) |*needs, places| needs.* = try .ofPlaces(arena, definitions, sources, places, .one_column);
            break :each each;
        } else null;
        return .{
            .arena = arena_state,
            .needs_of_each = needs_of_each,
            .part_count = query.part_count,
            .sorts_one_row = order_by.len > 0 and query.tables.len == 0,
            .source = source,
            .keys = if (is_sorted) keys else &.{},
            .key_terms = if (is_sorted) key_terms else &.{},
            .columns = columns,
            .distinct_collations = if (is_distinct) distinct_collations else null,
            .key_needs = key_needs,
            .column_needs = column_needs,
            .aggregation = aggregation,
            .limit = limit,
            .order = own_order,
            .lacks_memory = lacks_memory,
        };
    }

    /// Frees all memory.
    pub fn deinit(self: *Plan) void {
        if (self.combination) |combination| combination.deinit();
        self.freeReordered();
        if (self.subqueries) |subqueries| subqueries.destroy();
        self.arena.deinit();
        self.* = undefined;
    }

    /// The indexes that the rows of each table can be found with. Each of them can still have `Index.is_usable` as false.
    fn usableIndexes(arena: Allocator, query: *const resolve.Query) Allocator.Error![]const []const Index {
        const usable = try arena.alloc([]const Index, query.tables.len);
        @memset(usable, &.{});
        for (query.tables) |*table| switch (table.join) {
            .right, .full => return usable,
            .inner, .cross, .left => {},
        };
        for (usable, query.tables) |*indexes, *table| {
            const all = table.entry.indexes;
            // As in sqlite3, `NOT INDEXED` leaves out the other indexes, but not the primary key that the table is stored by. That one comes first.
            indexes.* = if (table.index != .none) all else if (table.definition.without_rowid) all[0..@min(1, all.len)] else &.{};
        }
        return usable;
    }

    /// Which tables can be kept in memory to find their rows.
    fn holdableTables(arena: Allocator, query: *const resolve.Query) Allocator.Error![]const bool {
        const has_right = for (query.tables) |*table| switch (table.join) {
            .right, .full => break true,
            .inner, .cross, .left => {},
        } else false;
        const holdable = try arena.alloc(bool, query.tables.len);
        for (holdable, query.tables) |*is_holdable, *table| is_holdable.* = !has_right and table.index != .none;
        return holdable;
    }

    /// Whether something of a row is still needed after the next one was read.
    pub fn keepsRows(self: *const Plan) bool {
        return self.keys.len > 0 or self.distinct_collations != null or self.aggregation != null;
    }

    /// Whether the rows are in the order of the `ORDER BY` if each table is read in the order of its rowids, or its reverse. That is so if
    /// the first term is the rowid of the first table, the second one that of the second table, and so on.
    fn hasTableOrder(query: *const resolve.Query) bool {
        const count = @min(query.order_by.len, query.tables.len);
        for (query.order_by[0..count], 0..) |*term, table| if (!rowid_range.isRowid(&term.expression, table)) return false;
        return count > 0;
    }

    /// What an index has to be sorted by to give the rows in the order of the `ORDER BY`. Returns null if no index can do so. `terms` has one for each term of it.
    fn wantedOrder(arena: Allocator, query: *const resolve.Query, terms: []const sort.Term) Allocator.Error!?index_search.Order {
        const wanted = try arena.alloc(index_search.OrderTerm, terms.len);
        for (wanted, terms, query.order_by) |*to, *term, *resolved| {
            to.* = index_search.OrderTerm.of(&resolved.expression, term.collation, term.is_descending) orelse return null;
            // An index has NULL before everything else, or after it if it is read from its end.
            if (to.source != .rowid and (term.nulls == .last) != term.is_descending) return null;
            // Of the rows that are the same for a `DISTINCT`, the first one that is read is given. If they differ in this term, that decides where it comes.
            if (query.is_distinct) for (query.columns) |*column| {
                if (resolve.isSame(&column.expression, &resolved.expression)) break;
            } else return null;
        }
        return .{ .terms = wanted };
    }

    /// Sorts `places` and returns the part at the start that has each of them once.
    fn withoutRepeats(places: []usize) []const usize {
        std.mem.sortUnstable(usize, places, {}, std.sort.asc(usize));
        var count: usize = 0;
        for (places) |place| {
            if (count > 0 and places[count - 1] == place) continue;
            places[count] = place;
            count += 1;
        }
        return places[0..count];
    }

    /// The terms of a `GROUP BY` with the collation `BINARY`.
    fn binaryTerms(arena: Allocator, group_by: []const resolve.Expression, preparer: *evaluate.Preparer) PlanError![]const *const resolve.Expression {
        var terms: std.ArrayList(*const resolve.Expression) = .empty;
        for (group_by) |*term| {
            if ((try preparer.prepareTerm(term, true)).collation == .binary) try terms.append(arena, term);
        }
        return terms.items;
    }

    /// For each column of the result, the term of the `GROUP BY` that sqlite3 takes its value from, if there is one. It does not
    /// do so for a column of a table. One that a `FULL JOIN` makes of several is an expression.
    fn columnKeys(arena: Allocator, query: *const resolve.Query) Allocator.Error![]const ?usize {
        const keys = try arena.alloc(?usize, query.columns.len);
        @memset(keys, null);
        for (query.group_columns, 0..) |found, index| {
            const column = found orelse continue;
            if (keys[column] != null) continue;
            const inner = resolve.withoutCollate(&query.columns[column].expression);
            if (inner.* != .name or inner.name == .merged or inner.name == .derived) keys[column] = index;
        }
        return keys;
    }
};

/// Which rows are a group, and in which order the groups are given.
const Grouping = struct {
    /// Two rows are in the same group if all of these are the same.
    keys: []const Expression,
    /// What `keys` need besides what the conditions of `Plan.source` do.
    needs: Needs,
    /// How to compare each of `keys`.
    collations: []const Collation,
    /// The order of the groups.
    terms: []const sort.Term,
    /// Whether there is one table and one of `keys` is its rowid. Then each row is a group of its own, and they are given in the order of the table.
    has_rowid: bool,
    /// Whether the order of the groups is that of the `ORDER BY`.
    is_ordered: bool,
    /// Whether the table is read from its last row to its first.
    is_backward: bool,

    /// `rows` has prepared the conditions. Adds the values that the terms need to it.
    fn init(arena: Allocator, query: *const resolve.Query, rows: *evaluate.Preparer) PlanError!Grouping {
        const first_place = rows.columns.items.len;
        const count = query.group_by.len;
        const keys = try arena.alloc(Expression, count);
        const collations = try arena.alloc(Collation, count);
        const terms = try arena.alloc(sort.Term, count);
        const has_directions = query.order_by.len == count;
        var has_same_terms = has_directions;
        var has_rowid = false;
        for (keys, collations, terms, query.group_by, 0..) |*key, *collation, *term, *resolved, i| {
            const prepared = try rows.prepareTerm(resolved, true);
            key.* = prepared.expression;
            collation.* = prepared.collation;
            // The directions count even if the terms are others.
            const is_descending = has_directions and query.order_by[i].is_descending;
            term.* = .{ .collation = prepared.collation, .is_descending = is_descending, .nulls = if (is_descending) .last else .first };
            has_rowid = has_rowid or (query.tables.len == 1 and rowid_range.isRowid(resolved, 0));
            if (has_same_terms) {
                const other = &query.order_by[i];
                has_same_terms = other.nulls == term.nulls and resolve.isSame(resolved, &other.expression);
            }
        }
        // The order of the table is that of the `ORDER BY` only if the rowid comes first.
        const is_ordered = has_same_terms and (!has_rowid or rowid_range.isRowid(&query.group_by[0], 0));
        return .{
            .keys = keys,
            .needs = try .init(arena, rows.definitions, rows.columns.items, first_place, rows.columns.items.len, .group_terms),
            .collations = collations,
            .terms = terms,
            .has_rowid = has_rowid,
            .is_ordered = is_ordered,
            .is_backward = has_rowid and is_ordered and terms[0].is_descending,
        };
    }
};

/// How to make one row from each group of rows.
const Aggregation = struct {
    /// null if there is no `GROUP BY`. Then all rows are one group, which is there even if there are no rows.
    grouping: ?Grouping,
    /// Empty if there is a `GROUP BY` but no aggregate function.
    calls: []const evaluate.Aggregate,
    /// What the arguments of `calls` need besides what the conditions of `Plan.source` and the keys do.
    argument_needs: Needs,
    /// The values that everything about a group is computed from, by their places.
    sources: []const evaluate.Source,
    /// Those of `sources` that come from one row of the table.
    row_needs: Needs,
    /// The groups for which this is not true are left out. null if there is no `HAVING`.
    having: ?Expression,
    /// Whether the table is read from its last row to its first.
    is_backward: bool,
    /// Whether the first row decides everything, because it has the smallest or largest rowid.
    needs_one_row: bool,

    /// `results` has prepared everything that is computed from a group, and `rows` everything that is computed from a row. The
    /// values from `argument_start` on are those that only the arguments of `calls` need. `searches` is what the conditions say
    /// about the rowid of the first table.
    fn init(
        arena: Allocator,
        calls: []const evaluate.Aggregate,
        results: *const evaluate.Preparer,
        rows: *const evaluate.Preparer,
        argument_start: usize,
        grouping: ?Grouping,
        having: ?Expression,
        searches: []const rowid_range.Search,
    ) Allocator.Error!Aggregation {
        const is_extreme_rowid = grouping == null and having == null and calls.len == 1 and calls[0].function.isExtreme() and
            rows.definitions.len == 1 and rowid_range.isRowid(&calls[0].resolved.arguments[0], 0);
        return .{
            .grouping = grouping,
            .calls = calls,
            .argument_needs = try .init(arena, rows.definitions, rows.columns.items, argument_start, rows.columns.items.len, .arguments),
            .sources = results.columns.items,
            .row_needs = try .init(arena, rows.definitions, results.columns.items, 0, results.columns.items.len, .group_values),
            .having = having,
            .is_backward = if (grouping) |*one| one.is_backward else is_extreme_rowid and calls[0].function == .max,
            .needs_one_row = is_extreme_rowid and !rowid_range.areListed(searches),
        };
    }

    /// The order in which the first row decides everything. Returns null if there is none, as with several functions.
    fn wantedOrder(self: *const Aggregation, arena: Allocator) Allocator.Error!?index_search.Order {
        if (self.grouping != null or self.having != null or self.calls.len != 1 or !self.calls[0].function.isExtreme()) return null;
        const call = &self.calls[0];
        const term = index_search.OrderTerm.of(&call.resolved.arguments[0], call.collation, call.function == .max) orelse return null;
        // For a `max`, NULL comes only after all other values.
        return .{ .terms = try arena.dupe(index_search.OrderTerm, &.{term}), .skips_null = call.function == .min };
    }
};

/// What is known of one group from its rows that were read so far.
const Group = struct {
    gpa: Allocator,
    aggregation: *const Aggregation,
    /// Owns the slices here, but not what is in `accumulators`, `seen`, and `values`.
    arena: std.heap.ArenaAllocator,
    /// The values of the terms of the `GROUP BY` in the first row, with their texts and blobs.
    keys: []const record.Value = &.{},
    /// One for each of `Aggregation.calls`.
    accumulators: []aggregate.Accumulator = &.{},
    /// The different values so far. One for each of `Aggregation.calls`, null if that has no `DISTINCT`.
    seen: []?distinct.Set = &.{},
    /// One for each of `Aggregation.sources`. Those of the table are NULL until there is a row.
    values: []record.Value = &.{},
    /// Owns the texts and blobs in `values` that come from the table.
    row_arena: std.heap.ArenaAllocator,
    has_row: bool = false,
    /// What the last `min` or `max` said about its value. As in sqlite3, this stays as it was when a `DISTINCT` leaves out
    /// the value.
    is_new_extreme: bool = true,
    /// Why an argument was refused. sqlite3 computes the arguments for one group after the other, so this counts only if the
    /// group is needed. After it, the other rows of the group do not matter.
    failure: ?evaluate.Error = null,

    fn create(gpa: Allocator, aggregation: *const Aggregation, keys: []const record.Value) Allocator.Error!*Group {
        const self = try gpa.create(Group);
        self.* = .{ .gpa = gpa, .aggregation = aggregation, .arena = .init(gpa), .row_arena = .init(gpa) };
        errdefer self.destroy();
        const arena = self.arena.allocator();
        self.keys = try distinct.copyRow(arena, keys);
        const calls = aggregation.calls;
        const accumulators = try arena.alloc(aggregate.Accumulator, calls.len);
        const seen = try arena.alloc(?distinct.Set, calls.len);
        const values = try arena.alloc(record.Value, aggregation.sources.len);
        for (accumulators, seen, calls) |*accumulator, *set, *call| {
            accumulator.* = .init(call.function, call.collation);
            set.* = if (call.is_distinct) .init(gpa, (&call.collation)[0..1]) else null;
        }
        for (values, aggregation.sources) |*value, source| value.* = if (source == .key) self.keys[source.key] else .null;
        self.accumulators = accumulators;
        self.seen = seen;
        self.values = values;
        return self;
    }

    fn destroy(self: *Group) void {
        for (self.accumulators) |*accumulator| accumulator.deinit(self.gpa);
        for (self.seen) |*set| if (set.*) |*one| one.deinit();
        self.row_arena.deinit();
        self.arena.deinit();
        self.gpa.destroy(self);
    }

    /// Takes the arguments from `row`, which has the values that they need. Nothing stays in `memory`.
    /// Returns whether the values beside the functions have to be those of this row.
    fn add(self: *Group, memory: *evaluate.Memory, row: []const record.Value) evaluate.Error!bool {
        var has_extreme = false;
        for (self.aggregation.calls, self.accumulators, self.seen) |*call, *accumulator, *seen| {
            has_extreme = has_extreme or call.function.isExtreme();
            // Each function copies what it keeps, so those of the others are not needed at the same time.
            var inner = memory.inner();
            defer inner.deinit();
            // No aggregate function has more, and this is done for every row.
            var few: [2]record.Value = undefined;
            const arguments = few[0..call.arguments.len];
            for (arguments, call.arguments) |*value, *argument| value.* = try evaluate.evaluate(&inner, argument, row);
            if (seen.*) |*set| if (!try set.add(arguments)) continue;
            const is_new = try accumulator.add(self.gpa, arguments);
            if (call.function.isExtreme()) self.is_new_extreme = is_new;
        }
        defer self.has_row = true;
        return if (has_extreme) self.is_new_extreme else !self.has_row;
    }

    /// Copies the values beside the functions, which were just read from a row into `values`, so that they stay after it.
    fn keepRow(self: *Group) Allocator.Error!void {
        _ = self.row_arena.reset(.{ .retain_with_limit = scan.retained_size });
        for (self.aggregation.row_needs.by_table) |*needs| for (needs.stored) |stored| switch (self.values[stored.place]) {
            .text, .blob => |*content| content.* = try self.row_arena.allocator().dupe(u8, content.*),
            .null, .integer, .real => {},
        };
    }

    /// Whether the order of its rows could decide if the group is refused.
    fn dependsOnOrder(self: *const Group) bool {
        for (self.accumulators) |*accumulator| if (accumulator.dependsOnOrder()) return true;
        return false;
    }

    /// Puts the results of the functions into `values`. They are valid until `destroy`.
    fn finish(self: *Group) evaluate.Error!void {
        if (self.failure) |err| return err;
        for (self.accumulators, 0..) |*accumulator, index| {
            const result = try accumulator.result();
            for (self.aggregation.sources, self.values) |source, *value| {
                if (source == .aggregate and source.aggregate == index) value.* = result;
            }
        }
    }
};

/// The groups that are not given yet, as far as they are known, and the last one that was.
const Groups = struct {
    gpa: Allocator,
    aggregation: *const Aggregation,
    /// Owns the values of the current row of the table, and what was needed to compute them.
    memory: evaluate.Memory,
    /// The one that `Rows.nextGroup` gave last.
    current: ?*Group = null,
    is_started: bool = false,
    /// If all rows were read, the groups that are left, the next one last.
    rest: std.ArrayList(*Group) = .empty,
    /// Finds a group by its keys while the rows are read.
    known: Known = .empty,
    /// If each row is a group, the one that the cursor is at. Its conditions are true. `memory` owns the values.
    waiting: ?Row = null,

    const Known = std.HashMapUnmanaged([]const record.Value, *Group, distinct.Context, std.hash_map.default_max_load_percentage);

    /// A row of the table.
    const Row = struct {
        /// By the places that `scan.Plan.value_count` counts.
        values: []record.Value,
        /// The values of the terms of the `GROUP BY`.
        keys: []const record.Value,
    };

    fn init(budget: *evaluate.Budget, aggregation: *const Aggregation) Groups {
        return .{ .gpa = budget.allocator(), .aggregation = aggregation, .memory = .init(budget) };
    }

    fn deinit(self: *Groups) void {
        self.release();
        for (self.rest.items) |group| group.destroy();
        self.rest.deinit(self.gpa);
        self.known.deinit(self.gpa);
        self.memory.deinit();
        self.* = undefined;
    }

    /// Frees the group that was given last.
    fn release(self: *Groups) void {
        if (self.current) |group| group.destroy();
        self.current = null;
    }

    /// Makes a group without rows and gives it.
    fn start(self: *Groups, keys: []const record.Value) Allocator.Error!*Group {
        const group: *Group = try .create(self.gpa, self.aggregation, keys);
        self.current = group;
        return group;
    }

    /// The group with these keys. Makes it if there is none. After an error, only `deinit` can be called.
    fn find(self: *Groups, keys: []const record.Value) Allocator.Error!*Group {
        const entry = try self.known.getOrPutContext(self.gpa, keys, .{ .collations = self.aggregation.grouping.?.collations });
        if (entry.found_existing) return entry.value_ptr.*;
        try self.rest.ensureUnusedCapacity(self.gpa, 1);
        const group: *Group = try .create(self.gpa, self.aggregation, keys);
        self.rest.appendAssumeCapacity(group);
        entry.key_ptr.* = group.keys;
        entry.value_ptr.* = group;
        return group;
    }

    /// Puts the groups in order after all rows were read.
    fn finish(self: *Groups) void {
        self.known.clearAndFree(self.gpa);
        self.memory.reset(.free_all);
        std.mem.sortUnstable(*Group, self.rest.items, self.aggregation.grouping.?.terms, struct {
            fn isAfter(terms: []const sort.Term, a: *Group, b: *Group) bool {
                return sort.orderKeys(terms, a.keys, b.keys) == .gt;
            }
        }.isAfter);
    }
};

/// The rows that a statement gives. `Database.query` and `Statement.query` make it.
///
/// Like a `Cursor`, this holds the lock on the file until `deinit`, even after the last row. A
/// statement without a table reads nothing from the file and holds no lock.
pub const Rows = struct {
    statement: *Statement,
    /// Whether `statement` is freed together with this.
    owns_statement: bool,
    all: PlanRows,
    /// Room for the current row. It is there from the start, so that no memory is needed to give a row that was found.
    row: []Value,

    /// The errors of reading and computing a row.
    pub const Error = scan.Error;

    /// Frees the memory and returns the borrowed pages. If no cursor and no other `Rows` is left, this
    /// also releases the lock. After this, a statement from `Database.prepare` can run again. Call it before
    /// `Statement.deinit` and `Database.close`.
    pub fn deinit(self: *Rows) void {
        self.all.deinit();
        self.statement.database.gpa.free(self.row);
        std.debug.assert(self.statement.budget.total == 0);
        self.statement.is_running = false;
        if (self.owns_statement) self.statement.deinit();
        self.* = undefined;
    }

    /// The number of values in each row.
    pub fn columnCount(self: *const Rows) usize {
        return self.row.len;
    }

    /// Moves to the next row for which the `WHERE` is true, and returns the values of its columns. With a
    /// `DISTINCT`, rows that are the same as an earlier one are left out.
    /// Returns null when there are no more, or when the `LIMIT` lets no more through. The values can be
    /// used until `next` or `deinit` is called. If the rows are sorted, or if there is an aggregate function or a `GROUP BY`
    /// without the rowid, the first call reads all of them, or as many as are needed if they come in the order of an index. It does that too if the tables are read in another order than the written one,
    /// and if several `SELECT`s are combined with anything but `UNION ALL`.
    ///
    /// As in sqlite3, the rows before an error are good, but there are none after it: calling this
    /// again gives the same error.
    pub fn next(self: *Rows) Error!?[]const Value {
        const values = try self.all.next() orelse return null;
        for (self.row, values) |*value, column| value.* = .fromRecord(column, .utf8);
        return self.row;
    }
};

/// The rows of all `SELECT`s of a `Plan`, without those in a `FROM`. They can be those of a whole statement, or of a `subquery.Run`.
pub const PlanRows = struct {
    /// Gives the rows of the first `SELECT`.
    first: SelectRows,
    /// Combines them with those of the others, if there are any.
    combined: ?*compound.Run,
    /// What `next` returned last, unless `SelectRows.waiting` stands for it.
    row: []const record.Value = &.{},

    /// Frees the memory and the cursors.
    pub fn deinit(self: *PlanRows) void {
        if (self.combined) |combined| combined.deinit();
        self.first.deinit();
        self.* = undefined;
    }

    /// Like `Rows.next`. After `setLazy`, only `value` tells the values.
    pub fn next(self: *PlanRows) Rows.Error!?[]const record.Value {
        const found = if (self.combined) |combined| combined.next(&self.first) else self.first.next();
        self.row = try found orelse return null;
        return self.row;
    }

    /// The value of a column of the current row.
    pub fn value(self: *PlanRows, column: usize) Rows.Error!record.Value {
        const current = if (self.combined) |combined| combined.currentPart(&self.first) else &self.first;
        return try current.waitingValue(column) orelse self.row[column];
    }

    /// Tells whether something else keeps the rows that this gives. Call it before the first `next`.
    pub fn setKept(self: *PlanRows, is_kept: bool) void {
        const keeps_rows = if (self.combined) |combined| combined.plan.keepsRows() else false;
        self.first.setKept(is_kept or keeps_rows);
        if (self.combined) |combined| for (combined.parts.items) |*part| part.setKept(is_kept or keeps_rows);
    }

    /// If `is_wanted`, a column is computed only when `value` is called, where sqlite3 does not compute it for every row either. Otherwise `next` computes all of them. Call it before the first `next`, each
    /// time that this starts again: the one that asks can read the tables in another order then, and need all values of a row at once.
    pub fn setLazy(self: *PlanRows, is_wanted: bool) void {
        const is_lazy = is_wanted and if (self.combined) |combined|
            !combined.plan.keepsRows() and combined.plan.limit == null
        else
            self.first.plan.limit == null and !self.first.plan.sorts_one_row;
        self.first.is_lazy = is_lazy;
        if (self.combined) |combined| for (combined.parts.items) |*part| {
            part.is_lazy = is_lazy;
        };
    }

    /// What `reset` changes if no index is used any more.
    pub fn plainer(self: *const PlanRows) scan.Plainer {
        var most = self.first.plainer();
        if (self.combined) |combined| for (combined.parts.items) |*part| {
            most = .max(most, part.plainer());
        };
        return most;
    }

    /// Goes back to the start and frees everything but the cursors. From then on, no index is used if that is `avoided`, and the tables are read in the written order. What was avoided before still is.
    /// This changes nothing about how much the statement can hold.
    pub fn reset(self: *PlanRows, avoided: scan.Scan.Avoided) void {
        self.row = &.{};
        if (self.combined) |combined| combined.reset(avoided);
        self.first.reset(avoided);
    }
};

/// The rows of one `SELECT`, which can be one of several that are combined.
pub const SelectRows = struct {
    /// The plan with the written order of the tables.
    written_plan: *Plan,
    /// `written_plan`, or its `Plan.reordered` until something is refused with that.
    plan: *const Plan,
    /// Which rows are given if `SELECT`s are combined. `Plan.limit` is null then. This stays as it was given, and `remaining` and `to_skip` count.
    window: Plan.Window = .{},
    /// Whether something else keeps the rows that this gives.
    is_kept: bool,
    /// Whether this is in the `FROM` of another `SELECT`. That one decides when everything starts again without indexes, because only it knows what else is kept. What else the budget has is not known here.
    is_inner: bool = false,
    /// Whether the columns of a row are computed only when `waitingValue` asks for them, as far as that is possible.
    is_lazy: bool = false,
    /// The values that the columns of the current row are computed from, if they are not computed yet.
    waiting: ?[]record.Value = null,
    /// Whether what all columns need of the current row was read.
    has_read_columns: bool = false,
    /// What the others that run with the same budget keep in it.
    outside: ?*const evaluate.Share = null,
    /// `Budget.max` before the first row was read.
    first_max: usize,
    /// Whether any rows were found with an index since `init`, also if it was not used any more after that.
    used_index: bool = false,
    /// Whether rows were given in the order of an index, also if nothing is left of that because `finish` was called. Without the index, they would come in another order, or be other ones.
    gave_ordered: bool = false,
    /// Gives the rows of the tables, joined, for which the `WHERE` is true. Everything else here works on what it gives.
    source: scan.Scan,
    /// Owns the values of the current row, and what was needed to compute them.
    memory: evaluate.Memory,
    /// Holds the rows if they are sorted, if they come in the order of an index, or if the tables are not read in the written order. It is there from the first `next` on.
    sorter: ?sort.Sorter = null,
    /// Holds the different rows if there is a `DISTINCT`. It is there from the first `next` on, until all rows are sorted.
    seen: ?distinct.Set = null,
    /// Holds the groups if there is a `GROUP BY` or an aggregate function. It is there from the first `next` on, until all rows are
    /// sorted.
    groups: ?Groups = null,
    state: State = .start,
    /// How many more rows to give. null if there is no limit.
    remaining: ?u64 = null,
    /// How many more rows to skip, of those for which the `WHERE` is true and that a `DISTINCT` keeps.
    to_skip: u64 = 0,
    /// How many rows `next` has returned.
    given_count: u64 = 0,

    const State = union(enum) {
        start,
        /// At a row, or right after it. If there is a `sorter`, all rows that are needed were read.
        row,
        /// There are no more rows.
        end,
        failed: Error,
    };

    const Error = Rows.Error;

    /// What can go wrong before `next` gives up.
    const FindError = Error || scan.NextError || error{
        /// The tables are not read in the written order, and only that order tells whether the statement is refused.
        WrittenOrderNeeded,
    };

    /// `plan` must stay where it is until `deinit`. `source` already has the cursors for `Plan.preferred`. `is_kept` tells whether something else keeps the rows that this gives.
    pub fn init(plan: *Plan, source: scan.Scan, budget: *evaluate.Budget, is_kept: bool) SelectRows {
        return .{ .written_plan = plan, .plan = plan.preferred(), .source = source, .is_kept = is_kept, .memory = .init(budget), .first_max = budget.max };
    }

    /// Sets which rows are given. Call it before the first `next` if this is one of several `SELECT`s. What they have read until now adds to what this one can hold.
    pub fn begin(self: *SelectRows, window: Plan.Window) void {
        std.debug.assert(self.state == .start);
        self.window = window;
        self.first_max = self.memory.budget.max;
    }

    /// Frees the memory and the cursors.
    pub fn deinit(self: *SelectRows) void {
        self.source.deinit();
        if (self.sorter) |*sorter| sorter.deinit();
        if (self.seen) |*seen| seen.deinit();
        if (self.groups) |*groups| groups.deinit();
        self.memory.deinit();
        self.* = undefined;
    }

    /// Frees everything but the cursors, which still hold the lock. There are no more rows then.
    pub fn finish(self: *SelectRows) void {
        self.release(self.source.avoided);
        self.state = .end;
    }

    /// Whether `startPlainly` changes anything about how the rows are found.
    pub fn canBePlainer(self: *const SelectRows) bool {
        return self.plainer() != .nothing;
    }

    /// What `startPlainly` or `reset` changes if no index is used any more.
    pub fn plainer(self: *const SelectRows) scan.Plainer {
        const own: scan.Plainer = if (self.plan.order != null or self.source.uses_order or self.gave_ordered) .order else if (self.used_index or self.source.uses_index) .way else .nothing;
        return .max(own, self.source.plainerInside());
    }

    /// Sets `is_kept`. Call it before the first `next`.
    pub fn setKept(self: *SelectRows, is_kept: bool) void {
        self.is_kept = is_kept;
        self.source.keeps_rows = self.plan.keepsRows() or is_kept;
    }

    /// Like `PlanRows.reset`.
    pub fn reset(self: *SelectRows, avoided: scan.Scan.Avoided) void {
        const is_plain = avoided == .indexes;
        self.release(if (is_plain) .indexes else self.source.avoided);
        self.state = .start;
        self.given_count = 0;
        if (is_plain) if (self.plan.order) |order| self.useWrittenPlan(order);
    }

    /// Goes back to the start, and from then on uses no index and the written order of the tables. Call it only if what this gave is not kept any more, and no other `SELECT` holds anything.
    pub fn startPlainly(self: *SelectRows) void {
        self.startAgain(.indexes);
        self.given_count = 0;
        if (self.plan.order) |order| self.useWrittenPlan(order);
    }

    /// Like `Rows.next`. The values are valid until this, `finish`, or `deinit` is called.
    pub fn next(self: *SelectRows) Error!?[]const record.Value {
        const budget = self.memory.budget;
        budget.is_full = false;
        // What was read until now belongs to the `SELECT` around this one.
        if (self.is_inner and self.state == .start) self.first_max = budget.max;
        const found = self.findRow() catch |err| self.findAgain(budget.explain(err)) catch |last_err| {
            const reason = budget.explain(last_err);
            self.state = .{ .failed = reason };
            return reason;
        };
        if (found == null) self.state = .end else self.given_count += 1;
        return found;
    }

    /// Called if the next row was refused for `reason`. If that can be the fault of an index or of the order of the tables, starts again without it, and returns the row that comes after those that
    /// were returned already. Otherwise this returns `reason`.
    fn findAgain(self: *SelectRows, reason: FindError) Error!?[]const record.Value {
        if (self.plan.order) |order| {
            // The written order can need less memory, because it does not have to hold the rows. If it runs out too, that is the reason.
            if (reason != error.OutOfMemory and !canDependOnOrder(reason)) return withoutOrder(reason);
            // The rows come in another order now, so it could not be told which ones were given. But all are found before the first one is given, and nothing can fail after that.
            std.debug.assert(self.given_count == 0);
            self.startAgain(.nothing);
            self.useWrittenPlan(order);
            if (reason == error.OutOfMemory) self.written_plan.dropReordered();
            return self.findRow() catch |err| self.findAgain(self.memory.budget.explain(err));
        }
        if (!self.source.isOrdered()) return self.findWithoutIndex(withoutOrder(reason));
        if (!canDependOnOrder(reason)) return withoutOrder(reason);
        // All rows are read before the first one is given, so none has to be left out now.
        std.debug.assert(self.given_count == 0);
        self.startAgain(.order);
        return self.findRow() catch |err| self.findWithoutIndex(withoutOrder(self.memory.budget.explain(err)));
    }

    /// Call it right after `startAgain`. `order` is that of the plan until now.
    fn useWrittenPlan(self: *SelectRows, order: []const usize) void {
        self.plan = self.written_plan;
        self.source.changePlan(&self.plan.source, order, self.plan.keepsRows() or self.is_kept);
    }

    /// Whether the statement may not be refused for `reason`, or for another one, if the rows are read in their usual order.
    fn canDependOnOrder(reason: FindError) bool {
        return switch (reason) {
            // There can be fewer pages for other things, and the rows that are not read do not add to what the statement can hold.
            error.TooBig, error.CacheFull, error.OrderNotWorthIt, error.WrittenOrderNeeded => true,
            // Another row can come first that is refused for another reason.
            error.IntegerOverflow, error.PatternTooLong, error.InvalidEscape => true,
            else => false,
        };
    }

    /// For when `canDependOnOrder` is false, or the rows are read in their usual order.
    fn withoutOrder(reason: FindError) Error {
        return switch (reason) {
            error.OrderNotWorthIt, error.WrittenOrderNeeded => unreachable,
            else => |err| err,
        };
    }

    /// The part of `findAgain` for an index that only tells which rows are read.
    ///
    /// An index needs pages in the cache too, and it can be deeper than the table. And the rows that it leaves out do not add to what the statement can hold.
    /// So without this, an index could be the only reason to refuse a statement. The rows are the same both times, and so is their order.
    fn findWithoutIndex(self: *SelectRows, reason: Error) Error!?[]const record.Value {
        switch (reason) {
            error.TooBig, error.CacheFull => {},
            else => return reason,
        }
        if (self.is_inner) return reason;
        const inside = self.source.plainerInside();
        if (!self.source.uses_index and inside == .nothing) return reason;
        // It could not be told which rows were given already.
        if (self.given_count > 0 and inside == .order) return reason;
        self.startAgain(.indexes);
        var to_repeat = self.given_count;
        while (to_repeat > 0) : (to_repeat -= 1) _ = (self.findRow() catch |err| return withoutOrder(err)) orelse return null;
        return self.findRow() catch |err| withoutOrder(err);
    }

    /// Goes back to the start. From then on, `avoided` is not used.
    fn startAgain(self: *SelectRows, avoided: scan.Scan.Avoided) void {
        self.release(avoided);
        self.memory.budget.max = self.first_max;
        self.state = .start;
    }

    /// Frees everything but the cursors. After this, `source` can only be started again.
    fn release(self: *SelectRows, avoided: scan.Scan.Avoided) void {
        // `source` forgets this.
        self.used_index = self.used_index or self.source.uses_index or self.source.uses_order;
        self.gave_ordered = self.gave_ordered or (self.source.uses_order and self.given_count > 0);
        if (self.sorter) |*sorter| sorter.deinit();
        if (self.seen) |*seen| seen.deinit();
        if (self.groups) |*groups| groups.deinit();
        self.sorter = null;
        self.seen = null;
        self.groups = null;
        self.source.restartWithout(avoided);
        self.memory.reset(.free_all);
        self.waiting = null;
        if (!self.is_inner) std.debug.assert(self.memory.budget.total == if (self.outside) |outside| outside.held else 0);
    }

    fn findRow(self: *SelectRows) FindError!?[]const record.Value {
        switch (self.state) {
            .start => {
                // sqlite3 computes the limit first. If that is 0, it computes nothing else.
                const window = if (self.plan.limit) |*limit| try limit.window(&self.memory) else self.window;
                self.remaining = window.remaining;
                self.to_skip = window.to_skip;
                if (self.remaining == 0) return null;
                // For a `min` or `max` alone, the first row in its order is enough.
                try self.source.start(&self.memory, if (self.plan.aggregation != null) 1 else self.remaining);
                self.state = .row;
                if (self.plan.aggregation) |*aggregation| self.groups = .init(self.memory.budget, aggregation);
                if (self.plan.distinct_collations) |collations| self.seen = .init(self.memory.budget.allocator(), collations);
                if (self.plan.keys.len > 0 or self.plan.order != null) try self.sortRows();
            },
            .row => if (self.remaining == 0) return null,
            .end => return null,
            .failed => |err| return err,
        }
        const row = try self.takeRow() orelse return null;
        if (self.remaining) |*remaining| remaining.* -= 1;
        return row;
    }

    fn takeRow(self: *SelectRows) FindError!?[]const record.Value {
        self.waiting = null;
        if (self.sorter) |*sorter| return sorter.next();
        while (try self.nextValues()) |values| {
            // A row that is there twice counts only once for the `OFFSET`.
            const distinct_columns = if (self.seen != null) try self.computeDistinct(values) orelse continue else null;
            if (self.to_skip > 0) {
                self.to_skip -= 1;
                continue;
            }
            // Without a `DISTINCT`, only now, so that a long value is not read for a row that is left out.
            if (distinct_columns) |columns| return columns;
            // sqlite3 computes everything about a group at once.
            if (!self.is_lazy or self.groups != null) return try self.computeColumns(values);
            self.waiting = values;
            self.has_read_columns = false;
            return &.{};
        }
        return null;
    }

    /// Computes a column of the current row. Returns null if `next` returned its value already.
    pub fn waitingValue(self: *SelectRows, column: usize) Error!?record.Value {
        const values = self.waiting orelse return null;
        if (self.plan.needs_of_each) |each| {
            try self.source.read(&self.memory, &each[column], values);
        } else if (!self.has_read_columns) {
            try self.source.read(&self.memory, &self.plan.column_needs, values);
            self.has_read_columns = true;
        }
        return try evaluate.evaluate(&self.memory, &self.plan.columns[column], values);
    }

    /// Moves to the next row of the tables for which the `WHERE` is true, or to the next group for which the `HAVING` is, and
    /// returns the values that everything else is computed from. They are valid until this is called again.
    fn nextValues(self: *SelectRows) FindError!?[]record.Value {
        if (self.groups == null) return self.source.next(&self.memory);
        while (try self.nextGroup()) |group| {
            try group.finish();
            if (self.plan.order != null and group.dependsOnOrder()) return error.WrittenOrderNeeded;
            self.forgetRow();
            if (group.aggregation.having) |*having| if (!try evaluate.isTrue(&self.memory, having, group.values)) continue;
            return group.values;
        }
        return null;
    }

    /// Returns the next group with all of its rows. The one before it is freed.
    fn nextGroup(self: *SelectRows) FindError!?*Group {
        const groups = &self.groups.?;
        groups.release();
        const is_first = !groups.is_started;
        groups.is_started = true;
        const grouping = if (groups.aggregation.grouping) |*grouping| grouping else {
            if (!is_first) return null;
            const group = try groups.start(&.{});
            while (try self.source.next(&groups.memory)) |values| {
                try self.addRow(group, values);
                if (group.failure != null or groups.aggregation.needs_one_row or self.source.isOrdered()) break;
            }
            if (!self.source.isOrdered()) return group;
            self.source.finish();
            // For a `min`, the rows with NULL were left out. One of them still has the values beside the function if there is no other row.
            if (!group.has_row and groups.aggregation.calls[0].function == .min and groups.aggregation.row_needs.by_table.len > 0) return error.OrderNotWorthIt;
            return group;
        };
        if (grouping.has_rowid) {
            if (is_first) groups.waiting = try self.nextGroupedRow(grouping);
            const row = groups.waiting orelse return null;
            const group = try groups.start(row.keys);
            try self.addRow(group, row.values);
            // sqlite3 gives a group only when it has found a row that is not in it. So a mistake in a condition for that row
            // comes first, but one in the argument of a function does not.
            if (group.failure == null) groups.waiting = try self.nextGroupedRow(grouping);
            return group;
        }
        if (is_first) {
            while (try self.nextGroupedRow(grouping)) |row| {
                const group = try groups.find(row.keys);
                if (group.failure == null) try self.addRow(group, row.values);
            }
            groups.finish();
        }
        groups.current = groups.rest.pop();
        return groups.current;
    }

    /// Like `Scan.next`, and also computes which group the row is in.
    fn nextGroupedRow(self: *SelectRows, grouping: *const Grouping) FindError!?Groups.Row {
        const groups = &self.groups.?;
        const values = try self.source.next(&groups.memory) orelse return null;
        try self.source.read(&groups.memory, &grouping.needs, values);
        return .{ .values = values, .keys = try compute(&groups.memory, grouping.keys, values) };
    }

    /// Adds the current row of the table to `group`. `values` has what the conditions and the keys need.
    fn addRow(self: *SelectRows, group: *Group, values: []record.Value) Error!void {
        const memory = &self.groups.?.memory;
        try self.source.read(memory, &group.aggregation.argument_needs, values);
        const is_taken = group.add(memory, values) catch |err| {
            if (err == error.OutOfMemory) return err;
            group.failure = err;
            return;
        };
        if (!is_taken) return;
        try self.source.read(memory, &group.aggregation.row_needs, group.values);
        try group.keepRow();
    }

    /// Leaves the rows that the `LIMIT` and `OFFSET` let through in `sorter`. Reads the whole table, unless the rows come in the order of the `ORDER BY`, or there is nothing to sort. Then the rows after these are not
    /// read, and the columns are not computed for those that the `OFFSET` skips.
    fn sortRows(self: *SelectRows) FindError!void {
        const plan = self.plan;
        const is_ordered = self.source.isOrdered() or plan.keys.len == 0;
        const window: Plan.Window = .{ .remaining = self.remaining, .to_skip = if (is_ordered) 0 else self.to_skip };
        // More rows than a `usize` can count are never held.
        const limit = if (window.end()) |count| std.math.cast(usize, count) else null;
        self.sorter = .init(self.memory.budget.allocator(), if (is_ordered) &.{} else plan.key_terms, limit);
        const sorter = &self.sorter.?;
        while (!is_ordered or !sorter.isFull()) {
            const values = try self.nextValues() orelse break;
            const distinct_columns = if (self.seen != null) try self.computeDistinct(values) orelse continue else null;
            if (is_ordered and self.to_skip > 0) {
                self.to_skip -= 1;
                continue;
            }
            // The columns can need these too.
            try self.source.read(&self.memory, &plan.key_needs, values);
            const keys = if (is_ordered) &.{} else try compute(&self.memory, plan.keys, values);
            // As in sqlite3, the columns are not computed for a row that is left out, unless there is a `DISTINCT`.
            if (!sorter.accepts(keys)) continue;
            try sorter.add(keys, distinct_columns orelse try self.computeColumns(values));
        }
        if (self.seen) |*seen| {
            seen.deinit();
            self.seen = null;
        }
        if (self.groups) |*groups| {
            groups.deinit();
            self.groups = null;
        }
        // Nothing of the rows that were read is needed any more.
        self.source.finish();
        self.memory.reset(.free_all);
        sorter.finish();
        while (self.to_skip > 0) : (self.to_skip -= 1) if (sorter.next() == null) break;
    }

    /// Computes the columns, and returns null if an earlier row had the same.
    fn computeDistinct(self: *SelectRows, values: []record.Value) Error!?[]const record.Value {
        const columns = try self.computeColumns(values);
        return if (try self.seen.?.add(columns)) columns else null;
    }

    fn computeColumns(self: *SelectRows, values: []record.Value) Error![]const record.Value {
        try self.source.read(&self.memory, &self.plan.column_needs, values);
        return compute(&self.memory, self.plan.columns, values);
    }

    fn forgetRow(self: *SelectRows) void {
        self.memory.reset(.{ .retain_with_limit = scan.retained_size });
    }

    fn compute(memory: *evaluate.Memory, expressions: []const Expression, values: []const record.Value) evaluate.Error![]const record.Value {
        const results = try memory.uncounted().alloc(record.Value, expressions.len);
        for (results, expressions) |*result, *expression| result.* = try evaluate.evaluate(memory, expression, values);
        return results;
    }
};

/// Records the lock on a file that no other process uses. Only one can be used at a time. Used only from tests.
pub const WatchedLock = struct {
    var vtable: Storage.VTable = undefined;
    /// What the file is locked with now.
    pub var level: Storage.LockLevel = undefined;

    /// Returns a handle to the same thing as `file`. Only `file` needs to be closed.
    pub fn wrap(file: Storage) Storage {
        vtable = file.vtable.*;
        vtable.lock = set;
        vtable.unlock = set;
        level = .none;
        return .{ .ptr = file.ptr, .vtable = &vtable };
    }

    fn set(_: *anyopaque, wanted: Storage.LockLevel) Storage.Error!void {
        level = wanted;
    }
};

/// Checks all rows of `sql`.
fn expectRows(expected: []const []const Value, db: *Database, sql: []const u8) !void {
    errdefer std.debug.print("sql: {s}\n", .{sql});
    var rows = try db.query(sql);
    defer rows.deinit();
    for (expected) |row| {
        try testing.expectEqual(row.len, rows.columnCount());
        try testing.expectEqualDeep(@as(?[]const Value, row), try rows.next());
    }
    for (0..2) |_| try testing.expectEqual(null, try rows.next());
}

/// Checks that `sql` starts, but gives `expected` in the place of its first row, however often it is asked.
fn expectFailure(expected: Rows.Error, db: *Database, sql: []const u8) !void {
    errdefer std.debug.print("sql: {s}\n", .{sql});
    var rows = try db.query(sql);
    defer rows.deinit();
    for (0..2) |_| try testing.expectError(expected, rows.next());
}

fn textValue(bytes: []const u8) Value {
    return .{ .text = .{ .bytes = bytes, .encoding = .utf8 } };
}

/// `abs` of the smallest integer, which is refused when it is computed.
const failing = "abs(-9223372036854775808)";

test "query: a table is filtered and computed" {
    var fixture: Fixture = undefined;
    // NULL, 7, 1, and `x`. The second row has only the first two values.
    try fixture.init(&.{ .{
        .sql = "CREATE TABLE t(id INTEGER PRIMARY KEY, n, r REAL, s DEFAULT 'd')",
        .node = .{ .rows = &.{ "\x05\x00\x01\x09\x0f\x07x", "\x03\x00\x01\x08" } },
    }, .{ .sql = "CREATE TABLE u(a, k PRIMARY KEY) WITHOUT ROWID", .node = .{ .index_items = &.{ "\x03\x01\x09\x05", "\x03\x01\x08\x06" } } } });
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    const first = [_]Value{ .{ .integer = 1 }, .{ .integer = 7 }, .{ .real = 1 }, textValue("x") };
    const second = [_]Value{ .{ .integer = 2 }, .{ .integer = 8 }, .null, textValue("d") };
    try expectRows(&.{ &first, &second }, db, "SELECT * FROM t");
    try expectRows(&.{&(first ++ first)}, db, "SELECT t.*, * FROM t WHERE n = 7;");
    try expectRows(&.{&.{ .{ .real = 1 }, textValue("real") }}, db, "SELECT r, typeof(r) FROM t WHERE r");
    try expectRows(&.{&.{ textValue("d8"), .{ .integer = 2 } }}, db, "SELECT s || n AS z, rowid FROM t WHERE z = 'd8' AND r IS NULL");
    try expectRows(&.{ &.{.{ .integer = 5 }}, &.{.{ .integer = 5 }} }, db, "SELECT 5 FROM T AS x");
    try expectRows(&.{&.{ .{ .integer = 0 }, .{ .integer = 6 } }}, db, "SELECT a, k FROM u WHERE a < 1");
    try expectRows(&.{}, db, "SELECT * FROM t WHERE n > 8");
}

test "query: without a table there is at most one row, and no lock" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{});
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, WatchedLock.wrap(fixture.file), .{});
    defer db.close();
    try expectRows(&.{&.{ .{ .integer = 3 }, .null }}, db, "SELECT 1 + 2, NULL");
    try expectRows(&.{&.{.{ .integer = 1 }}}, db, "SELECT 1 AS n WHERE n AND 'a' < 'b'");
    try expectRows(&.{}, db, "SELECT " ++ failing ++ " WHERE NULL");
    var rows = try db.query("SELECT 1");
    defer rows.deinit();
    try testing.expectEqual(.none, WatchedLock.level);
}

test "query: a prepared statement holds the lock only while it runs" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{.{ .sql = "CREATE TABLE t(a)", .node = .{ .rows = &.{"\x02\x09"} } }});
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, WatchedLock.wrap(fixture.file), .{});
    defer db.close();
    const statement = try db.prepare("SELECT a FROM t WHERE a = ?");
    defer statement.deinit();
    try testing.expectEqual(.none, WatchedLock.level);
    for ([_]i64{ 0, 1 }) |integer| {
        try statement.bind(1, .{ .integer = integer });
        try testing.expectEqual(.none, WatchedLock.level);
        var rows = try statement.query();
        defer testing.expectEqual(.none, WatchedLock.level) catch @panic("a lock is left");
        defer rows.deinit();
        try testing.expectEqual(integer == 1, try rows.next() != null);
        try testing.expectEqual(null, try rows.next());
        try testing.expectEqual(.shared, WatchedLock.level);
    }
    for ([_][]const u8{ "SELECT", "SELECT nope", "SELECT ?0", "SELECT @a" }) |sql| {
        if (db.prepare(sql)) |_| return error.NotRefused else |_| try testing.expectEqual(.none, WatchedLock.level);
    }
}

test "query: a variable without a value is NULL" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{.{ .sql = "CREATE TABLE t(a)", .node = .{ .rows = &.{ "\x02\x09", "\x02\x08" } } }});
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    try expectRows(&.{&.{ .null, .{ .integer = 1 }, textValue("null") }}, db, "SELECT ?, :a IS NULL, typeof(?9)");
    try expectRows(&.{}, db, "SELECT a FROM t WHERE a = ?1 OR rowid = :id");
    try expectRows(&.{ &.{.{ .integer = 1 }}, &.{.{ .integer = 0 }} }, db, "SELECT a FROM t WHERE ? IS NULL ORDER BY ?");
    try expectFailure(error.DatatypeMismatch, db, "SELECT a FROM t LIMIT ?");
}

test "query: conditions without a column are computed once, before the table is read" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{ .{ .sql = "CREATE TABLE t(a)", .node = .{ .rows = &.{"\x02\x09"} } }, .{ .sql = "CREATE TABLE u(a)" }, .{ .sql = "CREATE TABLE v(a)", .node = .index_leaf } });
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    // `u` has no rows, and `v` cannot be read.
    try expectFailure(error.IntegerOverflow, db, "SELECT 1 FROM u WHERE a = 1 AND " ++ failing);
    try expectFailure(error.IntegerOverflow, db, "SELECT 1 FROM t WHERE (a = 2 AND " ++ failing ++ ") COLLATE nocase");
    try expectRows(&.{}, db, "SELECT 1 FROM v WHERE a AND 0.0 AND " ++ failing);
    try expectFailure(error.Corrupt, db, "SELECT 1 FROM v WHERE 1");
    // These have a column, even if its value does not matter.
    try expectRows(&.{}, db, "SELECT 1 FROM u WHERE (a OR 1) = " ++ failing);
    try expectRows(&.{}, db, "SELECT " ++ failing ++ " FROM u");
    // Here it is known that the condition is false.
    try expectRows(&.{}, db, "SELECT 1 FROM t WHERE abs(-9223372036854775808 + 0 * a) AND abs(a) IN ()");
    try expectRows(&.{}, db, "SELECT 1 FROM v WHERE (abs(a) AND false) OR 0");
    try expectRows(&.{}, db, "SELECT 1 FROM t WHERE a = 2 AND (" ++ failing ++ " OR a)");
    try expectFailure(error.IntegerOverflow, db, "SELECT 1 FROM t WHERE a = 1 AND (" ++ failing ++ " OR a)");
}

test "query: rows before an error are good, and none come after it" {
    var fixture: Fixture = undefined;
    // 1, the smallest integer, and 0.
    try fixture.init(&.{.{ .sql = "CREATE TABLE t(a)", .node = .{ .rows = &.{ "\x02\x09", "\x02\x06\x80\x00\x00\x00\x00\x00\x00\x00", "\x02\x08" } } }});
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    var rows = try db.query("SELECT abs(a) FROM t");
    defer rows.deinit();
    try testing.expectEqualDeep(@as(?[]const Value, &.{.{ .integer = 1 }}), try rows.next());
    for (0..2) |_| try testing.expectError(error.IntegerOverflow, rows.next());
}

test "query: what is not supported and what is wrong is refused, and no lock is left" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{ .{ .sql = "CREATE TABLE t(a, b COLLATE nope)" }, .{ .sql = "CREATE TABLE u(a, b AS (a))" } });
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, WatchedLock.wrap(fixture.file), .{});
    defer db.close();
    for ([_]struct { Database.QueryError, []const []const u8 }{
        .{ error.Unsupported, &.{
            "SELECT count(*) FILTER (WHERE a) FROM t",      "SELECT count(a ORDER BY a) FROM t",        "SELECT 1 FROM t FULL JOIN u",                       "SELECT 1 FROM t JOIN u",
            "SELECT (SELECT 1)",                            "SELECT 1 UNION VALUES (2)",                "SELECT a FROM u",                                   "SELECT 1 FROM sqlite_schema",
            "INSERT INTO t VALUES (1)",                     "SELECT a -> 1 FROM t",                     "SELECT a FROM t WHERE @a",                          "SELECT json_group_array(a) FROM t",
            "SELECT json_group_array(a) FROM t GROUP BY a", "SELECT group_concat(a ORDER BY a) FROM t", "SELECT group_concat(a, 1) FILTER (WHERE a) FROM t", "SELECT count(*) OVER () FROM t",
            "SELECT sum(a) FROM u",                         "SELECT 1 FROM u GROUP BY a",
        } },
        .{ error.MisusedAggregate, &.{
            "SELECT a FROM t LIMIT count(*)",                "SELECT count(*) FROM t LIMIT 1 OFFSET max(1)", "SELECT a FROM t ORDER BY max(a)", "SELECT a FROM t ORDER BY rowid, count(*)",
            "SELECT 1 FROM t WHERE count(*) > 0",            "SELECT count(*) FROM t WHERE count(*) > 0",    "SELECT sum(count(*)) FROM t",     "SELECT 1 FROM t WHERE count(*) OR 1",
            "SELECT count(*) FROM t WHERE sum(a) IN ()",     "SELECT count(*) FROM t ORDER BY sum(max(a))",  "SELECT 1 FROM t GROUP BY max(a)", "SELECT 1 FROM t WHERE sum(a) GROUP BY a",
            "SELECT 1 FROM t GROUP BY a HAVING sum(max(a))",
        } },
        .{ error.MisusedAlias, &.{ "SELECT count(*) AS n FROM t ORDER BY sum(n)", "SELECT count(*) AS n FROM t GROUP BY n", "SELECT a, count(*) FROM t GROUP BY 2" } },
        .{ error.MisusedHaving, &.{ "SELECT a FROM t HAVING a > 2", "SELECT 1 FROM t HAVING count(*)", "SELECT 1 HAVING 1" } },
        .{ error.OutOfRange, &.{ "SELECT a FROM t GROUP BY 2", "SELECT a FROM t GROUP BY a, 0" } },
        .{ error.NotOneStatement, &.{ "", " ; -- a", "SELECT 1; SELECT 2" } },
        .{ error.Syntax, &.{ "SELECT", "SELECT 1; SELECT", "SELECT 1 FROM t WHERE" } },
        .{ error.Unreadable, &.{"SELECT 'a"} },
        .{ error.UnknownTable, &.{ "SELECT 1 FROM nope", "SELECT u.* FROM t" } },
        .{ error.MissingTable, &.{"SELECT *"} },
        .{ error.UnknownIndex, &.{"SELECT 1 FROM t INDEXED BY nope"} },
        .{ error.UnknownColumn, &.{ "SELECT nope FROM t", "SELECT a", "SELECT 1 FROM t WHERE nope", "SELECT a FROM t LIMIT a", "SELECT 1 AS z LIMIT 0 OFFSET z" } },
        .{ error.UnknownFunction, &.{ "SELECT nope(a) FROM t", "SELECT 1 FROM t WHERE 0 AND nope(1)" } },
        .{ error.WrongArgumentCount, &.{ "SELECT abs() FROM t", "SELECT max()", "SELECT sum() FROM t", "SELECT 1 FROM t WHERE avg(a, 1)", "SELECT count(DISTINCT) FROM t", "SELECT total(*) FROM t", "SELECT group_concat() FROM t", "SELECT group_concat(a, 1, 2) FROM t", "SELECT group_concat(DISTINCT a, 1) FROM t", "SELECT 1 FROM t GROUP BY a HAVING 0 AND group_concat(DISTINCT a, 1)" } },
        .{ error.UnknownCollation, &.{ "SELECT b = 1 FROM t", "SELECT 1 FROM t WHERE a AND b > 1", "SELECT 1 FROM t WHERE abs(b = 1) IN ()", "SELECT max(b) FROM t", "SELECT count(DISTINCT b) FROM t", "SELECT 1 FROM t GROUP BY b", "SELECT 1 FROM t GROUP BY a HAVING b = 1", "SELECT DISTINCT b FROM t GROUP BY a" } },
        .{ error.HexTooBig, &.{ "SELECT 0x10000000000000000 WHERE 0", "SELECT 1 OR sum(0x10000000000000000) FROM t", "SELECT 1 FROM t GROUP BY 0x10000000000000000", "SELECT 1 FROM t GROUP BY a HAVING 0x10000000000000000" } },
    }) |case| for (case[1]) |sql| {
        errdefer std.debug.print("sql: {s}\n", .{sql});
        try testing.expectError(case[0], db.query(sql));
        try testing.expectEqual(.none, WatchedLock.level);
    };
}

test "query: a statement that would need too much memory is refused before it is prepared" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{.{ .sql = "CREATE TABLE t(a, b)" }});
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, WatchedLock.wrap(fixture.file), .{});
    defer db.close();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // `count` times `part`, with a comma between them.
    const list = struct {
        fn list(gpa: Allocator, part: []const u8, count: usize) Allocator.Error![]const u8 {
            const text = try gpa.alloc(u8, count * (part.len + 1));
            for (0..count) |i| {
                @memcpy(text[i * (part.len + 1) ..][0..part.len], part);
                text[(i + 1) * (part.len + 1) - 1] = ',';
            }
            return text[0 .. text.len - 1];
        }
    }.list;
    const wide = try std.mem.concat(arena.allocator(), u8, &.{ "SELECT 1 IN (", try list(arena.allocator(), "1", 1000), ") AS z FROM t " });
    const in_condition = try std.mem.concat(arena.allocator(), u8, &.{ wide, "WHERE 1 IN (" });
    const in_order = try std.mem.concat(arena.allocator(), u8, &.{ wide, "ORDER BY " });
    for ([_]struct { ?Database.QueryError, []const u8, []const u8, usize, []const u8 }{
        .{ null, "SELECT ", "1", 2000, " LIMIT 0" },
        .{ error.TooManyColumns, "SELECT ", "1", 2001, "" },
        .{ null, "SELECT ", "*", 1000, " FROM t" },
        .{ error.TooManyColumns, "SELECT 1, ", "*", 1000, " FROM t" },
        .{ error.TooManyColumns, "SELECT ", "t.*", 1001, " FROM t" },
        .{ null, "SELECT a FROM t ORDER BY ", "b", 2000, "" },
        .{ error.TooManyColumns, "SELECT a FROM t ORDER BY ", "b", 2001, "" },
        .{ error.TooManyColumns, "SELECT a FROM t GROUP BY ", "b", 2001, "" },
        // Here `z` has 1002 parts, and the condition has 2 besides those of each `z`.
        .{ null, in_condition, "z", 990, ")" },
        .{ error.StatementTooLarge, in_condition, "z", 1000, ")" },
        .{ error.StatementTooLarge, in_order, "1", 1000, "" },
    }) |case| {
        const sql = try std.mem.concat(arena.allocator(), u8, &.{ case[1], try list(arena.allocator(), case[2], case[3]), case[4] });
        errdefer std.debug.print("sql: {s}...{s}, {d} times {s}\n", .{ case[1][0..@min(case[1].len, 30)], case[4], case[3], case[2] });
        if (case[0]) |expected| try testing.expectError(expected, db.query(sql)) else try expectRows(&.{}, db, sql);
        try testing.expectEqual(.none, WatchedLock.level);
    }
    const long = try arena.allocator().alloc(u8, max_len + 1);
    @memset(long, ' ');
    @memcpy(long[0.."SELECT 1".len], "SELECT 1");
    try expectRows(&.{&.{.{ .integer = 1 }}}, db, long[0..max_len]);
    try testing.expectError(error.StatementTooLong, db.query(long));
    try testing.expectError(error.StatementTooLong, db.prepare(long));
}

test "query: only so many different aggregate functions are computed" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{.{ .sql = "CREATE TABLE t(a)" }});
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    for ([_]usize{ evaluate.max_aggregates, evaluate.max_aggregates + 1 }) |count| {
        var sql: std.ArrayList(u8) = .empty;
        defer sql.deinit(testing.allocator);
        // The same one counts only once.
        try sql.appendSlice(testing.allocator, "SELECT 1 IN (sum(0)");
        for (0..count) |i| try sql.print(testing.allocator, ", sum({d})", .{i});
        try sql.appendSlice(testing.allocator, ") FROM t");
        if (count > evaluate.max_aggregates) try testing.expectError(error.TooManyAggregates, db.query(sql.items)) else try expectRows(&.{&.{.null}}, db, sql.items);
    }
}

test "query: a function that only sqlite3 has is not supported, rather than unknown" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{.{ .sql = "CREATE TABLE t(a)" }});
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    for ([_][]const u8{ "SELECT iif(a, 1, 2) FROM t", "SELECT PRINTF(a, 1) FROM t", "SELECT 1 FROM t WHERE string_agg()", "SELECT 1 OR char(65)" }) |sql| {
        errdefer std.debug.print("sql: {s}\n", .{sql});
        try testing.expectError(error.Unsupported, db.query(sql));
    }
}

test "query: only what the expressions need is read from a row" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{ .{ .sql = "CREATE TABLE t(a, b, c, d DEFAULT CURRENT_TIME)" }, .{ .sql = "CREATE TABLE u(a)" }, .{ .sql = "CREATE TABLE v(a)" } });
    defer fixture.deinit();
    // One row with 5, a blob of 1023 bytes, and 6. 38 bytes stay on the page, and pages 3 and 4 hold the rest.
    const page_size = tree_fixture.test_page_size;
    const usable_size = tree_fixture.test_usable_size;
    const cell = "\x88\x06\x01" ++ "\x05\x01\x90\x0a\x01" ++ "\x05" ++ @as([32]u8, @splat('x')) ++ "\x00\x00\x00\x03";
    const offset = usable_size - cell.len;
    try fixture.file.writeAt("\x0d\x00\x00\x00\x01" ++ [_]u8{ offset >> 8, offset & 0xff, 0, offset >> 8, offset & 0xff }, page_size);
    try fixture.file.writeAt(cell, page_size + offset);
    var chunk: [usable_size]u8 = @splat('x');
    chunk[0..4].* = .{ 0, 0, 0, 4 };
    try fixture.file.writeAt(&chunk, 2 * page_size);
    chunk[0..4].* = @splat(0);
    chunk[usable_size - 1] = 6;
    try fixture.file.writeAt(&chunk, 3 * page_size);

    const blob: Value = .{ .blob = &@as([1023]u8, @splat('x')) };
    for ([_]struct { []const u8, []const []const Value, u64 }{
        .{ "SELECT 1, rowid FROM t", &.{&.{ .{ .integer = 1 }, .{ .integer = 1 } }}, 1 },
        .{ "SELECT a FROM t WHERE a = 5", &.{&.{.{ .integer = 5 }}}, 1 },
        // The condition is false, so the blob is not read.
        .{ "SELECT b FROM t WHERE a = 6", &.{}, 1 },
        // To get to a value after the blob, the chain has to be followed.
        .{ "SELECT c, a FROM t WHERE c", &.{&.{ .{ .integer = 6 }, .{ .integer = 5 } }}, 3 },
        .{ "SELECT c, b, a FROM t", &.{&.{ .{ .integer = 6 }, blob, .{ .integer = 5 } }}, 3 },
    }) |case| {
        errdefer std.debug.print("sql: {s}\n", .{case[0]});
        var counted: FaultStorage = .init(testing.allocator, .{ .n = std.math.maxInt(u64), .options = .{ .op = .read } });
        const file = try counted.wrap(try fixture.mem.open());
        defer file.close();
        const db: *Database = try .open(testing.allocator, file, .{});
        defer db.close();
        const before = counted.count;
        try expectRows(case[1], db, case[0]);
        // One more for the header of the file.
        try testing.expectEqual(1 + case[2], counted.count - before);
    }
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    // There is no value for `d`, and its default is not known. This matters only if it is needed.
    try expectFailure(error.Unsupported, db, "SELECT d FROM t");
    // Damage is noticed only in what is read.
    try fixture.file.writeAt(&.{ 0, 0, 0, 9 }, 2 * page_size);
    try expectRows(&.{&.{.{ .integer = 5 }}}, db, "SELECT a FROM t");
    for ([_][]const u8{ "SELECT b FROM t", "SELECT c FROM t" }) |sql| try expectFailure(error.Corrupt, db, sql);
}

test "query: LIMIT and OFFSET choose rows by position" {
    var fixture: Fixture = undefined;
    // 1, 2, 3, and 4.
    try fixture.init(&.{ .{ .sql = "CREATE TABLE t(a)", .node = .{ .rows = &.{ "\x02\x09", "\x02\x01\x02", "\x02\x01\x03", "\x02\x01\x04" } } }, .{ .sql = "CREATE TABLE u(a)", .node = .index_leaf } });
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    for ([_]struct { []const u8, []const i64 }{
        .{ "LIMIT 2", &.{ 1, 2 } },
        .{ "LIMIT 2 OFFSET 1", &.{ 2, 3 } },
        .{ "LIMIT 1, 2", &.{ 2, 3 } },
        .{ "LIMIT 9 OFFSET 3", &.{4} },
        .{ "LIMIT 1 OFFSET 4", &.{} },
        .{ "LIMIT 0", &.{} },
        .{ "LIMIT -1 OFFSET -5", &.{ 1, 2, 3, 4 } },
        .{ "LIMIT -9223372036854775808 OFFSET 2", &.{ 3, 4 } },
        .{ "LIMIT 9223372036854775807 OFFSET 9223372036854775807", &.{} },
        .{ "LIMIT '2' OFFSET 1.0", &.{ 2, 3 } },
        .{ "LIMIT 1 + 1 OFFSET true", &.{ 2, 3 } },
        .{ "LIMIT 1 OFFSET -0.0", &.{1} },
        // Only the rows that the condition keeps count.
        .{ "WHERE a <> 2 LIMIT 2 OFFSET 1", &.{ 3, 4 } },
    }) |case| {
        var sql: [128]u8 = undefined;
        var expected: [4][1]Value = undefined;
        var rows: [4][]const Value = undefined;
        for (case[1], 0..) |integer, i| {
            expected[i] = .{.{ .integer = integer }};
            rows[i] = &expected[i];
        }
        try expectRows(rows[0..case[1].len], db, try std.fmt.bufPrint(&sql, "SELECT a FROM t {s}", .{case[0]}));
    }
    for ([_][]const u8{ "1.5", "NULL", "'x'", "x'31'", "'-0.0'", "1 OFFSET 1.5", "-1 OFFSET NULL", "9223372036854775808" }) |limit| {
        var sql: [128]u8 = undefined;
        try expectFailure(error.DatatypeMismatch, db, try std.fmt.bufPrint(&sql, "SELECT a FROM t WHERE 0 LIMIT {s}", .{limit}));
    }
    // The limit is computed first. If it is 0, nothing else is computed, and `u`, which cannot be read, is not read.
    try expectFailure(error.IntegerOverflow, db, "SELECT 1 LIMIT " ++ failing);
    try expectFailure(error.DatatypeMismatch, db, "SELECT 1 WHERE " ++ failing ++ " LIMIT 'x'");
    try expectRows(&.{}, db, "SELECT 1 FROM u WHERE " ++ failing ++ " LIMIT 0 OFFSET 'x'");
    try expectFailure(error.Corrupt, db, "SELECT 1 FROM u LIMIT 1");
    // Without a table, there is one row.
    try expectRows(&.{&.{.{ .integer = 1 }}}, db, "SELECT 1 LIMIT 2");
    try expectRows(&.{}, db, "SELECT " ++ failing ++ " LIMIT 1 OFFSET 1");
}

test "query: LIMIT stops before a later mistake, and OFFSET does not compute the columns of what it skips" {
    var fixture: Fixture = undefined;
    // 1, the smallest integer, and 0.
    try fixture.init(&.{.{ .sql = "CREATE TABLE t(a)", .node = .{ .rows = &.{ "\x02\x09", "\x02\x06\x80\x00\x00\x00\x00\x00\x00\x00", "\x02\x08" } } }});
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    try expectRows(&.{&.{.{ .integer = 1 }}}, db, "SELECT abs(a) FROM t LIMIT 1");
    try expectRows(&.{&.{.{ .integer = 0 }}}, db, "SELECT abs(a) FROM t LIMIT 5 OFFSET 2");
    try expectRows(&.{&.{.{ .integer = 1 }}}, db, "SELECT a FROM t WHERE abs(a) LIMIT 1");
    // The condition is computed for a skipped row too.
    try expectFailure(error.IntegerOverflow, db, "SELECT a FROM t WHERE abs(a) = 0 LIMIT 1");
    try expectFailure(error.IntegerOverflow, db, "SELECT a FROM t WHERE abs(a) LIMIT 1 OFFSET 1");
}

test "query: only the rows whose rowids the conditions let through are read" {
    var fixture: Fixture = undefined;
    // 1, 2, a row that is damaged, 4, and 5.
    try fixture.init(&.{ .{
        .sql = "CREATE TABLE t(id INTEGER PRIMARY KEY, a)",
        .node = .{ .rows = &.{ "\x03\x00\x09", "\x03\x00\x01\x02", "\x7f", "\x03\x00\x01\x04", "\x03\x00\x01\x05" } },
    }, .{ .sql = "CREATE TABLE u(a)", .node = .index_leaf } });
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    for ([_]struct { []const u8, []const i64 }{
        .{ "id = 2", &.{2} },
        .{ "'2' = rowid COLLATE nocase AND a", &.{2} },
        .{ "id = 2 AND a = 3", &.{} },
        .{ "id = 6", &.{} },
        .{ "id = 2.5", &.{} },
        .{ "id IS 2", &.{2} },
        .{ "id < 3 AND a", &.{ 1, 2 } },
        .{ "a AND 3 > z", &.{ 1, 2 } },
        .{ "a AND id > 3.5 ORDER BY id DESC", &.{ 5, 4 } },
        .{ "a AND id <= 2 ORDER BY id DESC", &.{ 2, 1 } },
        .{ "a AND id >= 4 AND id < 5", &.{4} },
        .{ "a AND id > 0 AND id > 3 AND id > 1", &.{ 4, 5 } },
        .{ "a AND id BETWEEN 1 + 1 AND '2'", &.{2} },
        .{ "a AND id BETWEEN 4 AND a", &.{ 4, 5 } },
        .{ "a AND id IN (5, 9, '1', NULL, 5.0, 'x', 1)", &.{ 1, 5 } },
        .{ "a AND id IN (5, 9, 1, 2) ORDER BY id DESC", &.{ 5, 2, 1 } },
        .{ "a AND id IN (5, 9, 1, 2) ORDER BY id DESC LIMIT 1 OFFSET 1", &.{2} },
        .{ "a AND id IN (5, 9, 1, 2) ORDER BY -a", &.{ 5, 2, 1 } },
        .{ "a AND (id > 4 OR id = 1 OR (id = 2 AND a = 3))", &.{ 1, 5 } },
        .{ "a AND (id > 4 OR id = 1) AND id <> 1", &.{5} },
        .{ "a AND (id < 3 OR id > 3) ORDER BY id DESC", &.{ 5, 4, 2, 1 } },
    }) |case| {
        var sql: [128]u8 = undefined;
        var expected: [5][2]Value = undefined;
        var rows: [5][]const Value = undefined;
        for (case[1], 0..) |id, i| {
            expected[i] = .{ .{ .integer = id }, .{ .integer = id } };
            rows[i] = &expected[i];
        }
        try expectRows(rows[0..case[1].len], db, try std.fmt.bufPrint(&sql, "SELECT id AS z, a FROM t WHERE {s}", .{case[0]}));
    }
    // These say too little about the rowid, or nothing.
    for ([_][]const u8{ "a", "id = 3 AND a", "+id = 1 AND a", "id <> 3 OR a", "id = 1 OR a", "a = 1 OR id = 1", "id = a", "id IS TRUE AND a", "id IN (1, a)", "NOT (id >= 3) AND a", "id IN (2, 3) AND a" }) |condition| {
        var sql: [128]u8 = undefined;
        var rows = try db.query(try std.fmt.bufPrint(&sql, "SELECT a FROM t WHERE {s}", .{condition}));
        defer rows.deinit();
        errdefer std.debug.print("condition: {s}\n", .{condition});
        const result = while (rows.next()) |row| {
            if (row == null) break {};
        } else |err| err;
        try testing.expectError(error.Corrupt, result);
    }
    // No page of the table is needed.
    for ([_][]const u8{ "rowid = NULL", "rowid = 1.5", "rowid > 'a'", "rowid IN (NULL, 'x')", "rowid > 5 AND rowid < 5" }) |condition| {
        var sql: [128]u8 = undefined;
        try expectRows(&.{}, db, try std.fmt.bufPrint(&sql, "SELECT a FROM u WHERE {s}", .{condition}));
    }
    try expectFailure(error.Corrupt, db, "SELECT a FROM u WHERE rowid = 1");
}

test "query: a value that the rowid is compared with is computed when sqlite3 needs it" {
    var fixture: Fixture = undefined;
    // 1 and 0.
    try fixture.init(&.{ .{ .sql = "CREATE TABLE t(a)", .node = .{ .rows = &.{ "\x02\x09", "\x02\x08" } } }, .{ .sql = "CREATE TABLE u(a)" } });
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    // To find the first row.
    for ([_][]const u8{
        "u WHERE rowid = " ++ failing,               "u WHERE rowid = 9 AND rowid > " ++ failing,             "u WHERE rowid IN (1, " ++ failing ++ ")",
        "u WHERE rowid > " ++ failing,               "u WHERE rowid < " ++ failing ++ " ORDER BY rowid DESC", "u WHERE rowid BETWEEN " ++ failing ++ " AND 0",
        // Once there is a first row, even if it is left out.
        "t WHERE a = 0 AND rowid < " ++ failing,     "t WHERE a = 5 AND rowid BETWEEN 2 AND " ++ failing,     "t WHERE a = 5 AND rowid > " ++ failing ++ " ORDER BY rowid DESC",
        // For the rows that the other conditions keep.
        "t WHERE rowid > 1 AND rowid > " ++ failing,
    }) |rest| {
        var sql: [128]u8 = undefined;
        try expectFailure(error.IntegerOverflow, db, try std.fmt.bufPrint(&sql, "SELECT 1 FROM {s}", .{rest}));
    }
    for ([_][]const u8{
        "u WHERE rowid < " ++ failing,                                  "t WHERE rowid > 9 AND rowid < " ++ failing,                   "t WHERE rowid BETWEEN 9 AND " ++ failing,
        "t WHERE rowid > 9 AND rowid > " ++ failing,                    "t WHERE rowid IN (7, 8) AND rowid IN (9, " ++ failing ++ ")", "t WHERE 0.0 AND rowid = " ++ failing,
        "t WHERE a = 5 AND rowid > 1 AND rowid > " ++ failing,          "t WHERE rowid = " ++ failing ++ " LIMIT 0",
            // An `OR` that is no list is computed for each row.
                          "u WHERE rowid < " ++ failing ++ " OR rowid > 5",
        "u WHERE rowid = 1 OR rowid < " ++ failing,
            // With the 9 in the place of the rowid, the value is not needed.
                            "t WHERE rowid = 9 AND rowid IN (9, " ++ failing ++ ")",       "t WHERE (rowid > 5 OR rowid > " ++ failing ++ ") AND rowid = 9",
        "t WHERE rowid BETWEEN 10 AND " ++ failing ++ " AND rowid = 9", "t WHERE rowid IS 9 AND rowid > " ++ failing,
    }) |rest| {
        var sql: [128]u8 = undefined;
        try expectRows(&.{}, db, try std.fmt.bufPrint(&sql, "SELECT 1 FROM {s}", .{rest}));
    }
}

test "query: an OR of conditions on the rowid stops at the side that is true" {
    var fixture: Fixture = undefined;
    // 1 and 0.
    try fixture.init(&.{.{ .sql = "CREATE TABLE t(a)", .node = .{ .rows = &.{ "\x02\x09", "\x02\x08" } } }});
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    const one: []const Value = &.{.{ .integer = 1 }};
    const two: []const Value = &.{.{ .integer = 2 }};
    try expectRows(&.{ one, two }, db, "SELECT rowid FROM t WHERE rowid > 0 OR rowid > " ++ failing);
    try expectRows(&.{ two, one }, db, "SELECT rowid FROM t WHERE rowid > 0 OR rowid > " ++ failing ++ " ORDER BY rowid DESC");
    try expectRows(&.{one}, db, "SELECT rowid FROM t WHERE rowid = 1 OR rowid > " ++ failing ++ " LIMIT 1");
    try expectRows(&.{one}, db, "SELECT rowid FROM t WHERE rowid = 1 AND (rowid = 1 OR rowid = " ++ failing ++ ")");
    // The row before the one that is refused is given.
    var rows = try db.query("SELECT rowid FROM t WHERE rowid = 1 OR rowid > " ++ failing);
    defer rows.deinit();
    try testing.expectEqualDeep(@as(?[]const Value, one), try rows.next());
    for (0..2) |_| try testing.expectError(error.IntegerOverflow, rows.next());
}

fn readRanges(gpa: Allocator, file: Storage) !void {
    const db: *Database = try .open(gpa, file, .{});
    defer db.close();
    var rows = try db.query("SELECT rowid FROM t WHERE (rowid IN (1, '3' || '', 4) OR rowid > 9) AND rowid BETWEEN 2 AND '3' || '' AND a");
    defer rows.deinit();
    try testing.expectEqualDeep(@as(?[]const Value, &.{.{ .integer = 3 }}), try rows.next());
    for (0..2) |_| try testing.expectEqual(null, try rows.next());
}

test "query: running out of memory in a condition on the rowid is reported without a leak" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{.{ .sql = "CREATE TABLE t(a)", .node = .{ .rows = &.{ "\x02\x09", "\x02\x09", "\x02\x09" } } }});
    defer fixture.deinit();
    try testing.checkAllAllocationFailures(testing.allocator, readRanges, .{fixture.file});
}

test "query: ORDER BY sorts by expressions, names, and numbers of columns" {
    var fixture: Fixture = undefined;
    // NULL, 2, `b`, `A`, and 1.
    try fixture.init(&.{ .{
        .sql = "CREATE TABLE t(id INTEGER PRIMARY KEY, a COLLATE nocase)",
        .node = .{ .rows = &.{ "\x03\x00\x00", "\x03\x00\x01\x02", "\x03\x00\x0fb", "\x03\x00\x0fA", "\x03\x00\x09" } },
    }, .{ .sql = "CREATE TABLE u(a)", .node = .index_leaf } });
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    for ([_]struct { []const u8, []const i64 }{
        .{ "ORDER BY a", &.{ 1, 5, 2, 4, 3 } },
        .{ "ORDER BY a DESC", &.{ 3, 4, 2, 5, 1 } },
        .{ "ORDER BY a NULLS LAST", &.{ 5, 2, 4, 3, 1 } },
        .{ "ORDER BY a DESC NULLS FIRST", &.{ 1, 3, 4, 2, 5 } },
        .{ "ORDER BY typeof(a) DESC, 1 DESC", &.{ 4, 3, 1, 5, 2 } },
        .{ "ORDER BY z COLLATE binary", &.{ 5, 4, 3, 2, 1 } },
        .{ "ORDER BY abs(id - 3), id", &.{ 3, 2, 4, 1, 5 } },
        // Without a term that tells them apart, the rows stay in the order of the table.
        .{ "ORDER BY 1 + 0 DESC", &.{ 1, 2, 3, 4, 5 } },
        .{ "WHERE id <> 2 ORDER BY a", &.{ 1, 5, 4, 3 } },
        .{ "ORDER BY a LIMIT 2", &.{ 1, 5 } },
        .{ "ORDER BY a LIMIT 2 OFFSET 2", &.{ 2, 4 } },
        .{ "ORDER BY a LIMIT 9 OFFSET 4", &.{3} },
        .{ "ORDER BY a LIMIT 1 OFFSET 5", &.{} },
        .{ "ORDER BY a LIMIT -1 OFFSET 3", &.{ 4, 3 } },
        .{ "ORDER BY a LIMIT 9223372036854775807 OFFSET 9223372036854775807", &.{} },
        // The table is read in this order.
        .{ "ORDER BY id", &.{ 1, 2, 3, 4, 5 } },
        .{ "ORDER BY rowid DESC, a", &.{ 5, 4, 3, 2, 1 } },
        .{ "ORDER BY id COLLATE nocase DESC LIMIT 2 OFFSET 1", &.{ 4, 3 } },
    }) |case| {
        var sql: [128]u8 = undefined;
        var expected: [5][2]Value = undefined;
        var rows: [5][]const Value = undefined;
        for (case[1], 0..) |id, i| {
            expected[i] = .{ .{ .integer = id }, .{ .integer = -id } };
            rows[i] = &expected[i];
        }
        try expectRows(rows[0..case[1].len], db, try std.fmt.bufPrint(&sql, "SELECT id, -id AS z FROM t {s}", .{case[0]}));
    }
    // Only the term `z` itself has the collation that is written for the column of the result.
    try expectRows(&.{ &.{textValue("A")}, &.{textValue("b")} }, db, "SELECT a COLLATE nocase AS z FROM t WHERE id IN (3, 4) ORDER BY z");
    try expectRows(&.{ &.{textValue("b")}, &.{textValue("A")} }, db, "SELECT a COLLATE nocase AS z FROM t WHERE id IN (3, 4) ORDER BY substr(z, 1) < 'a', +z");
    // The values of a sorted row are its own, and not those of the row that was read last.
    try expectRows(&.{ &.{textValue("A")}, &.{textValue("b")} }, db, "SELECT a FROM t WHERE a > 'a' OR a = 'a' ORDER BY a");
    try expectRows(&.{}, db, "SELECT a FROM u ORDER BY a LIMIT 0");
    try expectFailure(error.Corrupt, db, "SELECT a FROM u ORDER BY a");
}

test "query: a mistake in or beside an ORDER BY is found only in what is computed" {
    var fixture: Fixture = undefined;
    // 1, the smallest integer, and 0.
    try fixture.init(&.{ .{
        .sql = "CREATE TABLE t(a)",
        .node = .{ .rows = &.{ "\x02\x09", "\x02\x06\x80\x00\x00\x00\x00\x00\x00\x00", "\x02\x08" } },
    }, .{ .sql = "CREATE TABLE u(a, b COLLATE nope)" } });
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    // All rows are computed before the first one is given.
    try expectFailure(error.IntegerOverflow, db, "SELECT abs(a) FROM t ORDER BY -rowid");
    try expectFailure(error.IntegerOverflow, db, "SELECT 1 FROM t ORDER BY abs(a) LIMIT 1");
    // With a limit, the second row is computed only if it can be one of the first.
    try expectRows(&.{&.{.{ .integer = 1 }}}, db, "SELECT abs(a) FROM t ORDER BY +rowid LIMIT 1");
    try expectFailure(error.IntegerOverflow, db, "SELECT abs(a) FROM t ORDER BY +rowid LIMIT 1 OFFSET 1");
    try expectFailure(error.IntegerOverflow, db, "SELECT abs(a) FROM t ORDER BY a LIMIT 1");
    // Nothing is sorted by the rowid, so the rows before the mistake are given, and the other terms are not computed.
    try expectRows(&.{&.{.{ .integer = 0 }}}, db, "SELECT abs(a) FROM t ORDER BY rowid DESC, abs(a) LIMIT 1");
    try expectRows(&.{&.{.{ .integer = 1 }}}, db, "SELECT 1 ORDER BY " ++ failing ++ ", 0x10000000000000000");
    try expectRows(&.{}, db, "SELECT 1 FROM u ORDER BY rowid, 0x10000000000000000");
    try expectRows(&.{}, db, "SELECT 1 FROM u ORDER BY " ++ failing);
    try expectRows(&.{}, db, "SELECT 1 FROM t ORDER BY " ++ failing ++ " LIMIT 0");
    for ([_]struct { Database.QueryError, []const u8 }{
        .{ error.HexTooBig, "SELECT 1 FROM u ORDER BY 0x10000000000000000" },
        .{ error.UnknownCollation, "SELECT 1 FROM u ORDER BY b" },
        .{ error.UnknownCollation, "SELECT 1 FROM u ORDER BY rowid, a COLLATE nope" },
        .{ error.UnknownCollation, "SELECT 1 ORDER BY 1 COLLATE nope" },
        .{ error.UnknownFunction, "SELECT 1 FROM u ORDER BY rowid, nope(1)" },
        .{ error.UnknownColumn, "SELECT 1 FROM u ORDER BY nope" },
        .{ error.OutOfRange, "SELECT 1 FROM u ORDER BY 2" },
    }) |case| {
        errdefer std.debug.print("sql: {s}\n", .{case[1]});
        try testing.expectError(case[0], db.query(case[1]));
    }
}

test "query: DISTINCT gives the first of the rows that are the same" {
    var fixture: Fixture = undefined;
    // 1, 1.0, NULL, `b`, `B`, NULL, and `b `.
    try fixture.init(&.{ .{
        .sql = "CREATE TABLE t(id INTEGER PRIMARY KEY, a COLLATE nocase)",
        .node = .{ .rows = &.{ "\x03\x00\x09", "\x03\x00\x07\x3f\xf0\x00\x00\x00\x00\x00\x00", "\x03\x00\x00", "\x03\x00\x0fb", "\x03\x00\x0fB", "\x03\x00\x00", "\x03\x00\x11b " } },
    }, .{ .sql = "CREATE TABLE u(a)", .node = .index_leaf } });
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    const one: Value = .{ .integer = 1 };
    const all = [_][]const Value{ &.{one}, &.{.null}, &.{textValue("b")}, &.{textValue("b ")} };
    for ([_]struct { []const u8, []const []const Value }{
        .{ "a FROM t", &all },
        .{ "a FROM t LIMIT 2", all[0..2] },
        // The rows that are left out do not count.
        .{ "a FROM t LIMIT 2 OFFSET 1", all[1..3] },
        .{ "a FROM t LIMIT -1 OFFSET 3", all[3..] },
        .{ "a FROM t LIMIT 0", &.{} },
        .{ "a FROM t WHERE id > 4", &.{ &.{textValue("B")}, &.{.null}, &.{textValue("b ")} } },
        // The collation is that of an ORDER BY.
        .{ "a COLLATE rtrim FROM t WHERE id > 3", &.{ &.{textValue("b")}, &.{textValue("B")}, &.{.null} } },
        .{ "a || '' FROM t WHERE id > 3", &.{ &.{textValue("b")}, &.{textValue("B")}, &.{.null}, &.{textValue("b ")} } },
        .{ "a FROM t ORDER BY a", &.{ all[1], all[0], all[2], all[3] } },
        .{ "a FROM t ORDER BY a DESC LIMIT 2 OFFSET 1", &.{ all[2], all[0] } },
        // The first of the rows that are the same decides its place.
        .{ "a FROM t ORDER BY -id", &.{ all[3], all[2], all[1], all[0] } },
        .{ "a FROM t ORDER BY id DESC", &.{ all[3], all[1], &.{textValue("B")}, &.{.{ .real = 1 }} } },
        .{ "typeof(a) FROM t ORDER BY typeof(a) = 'null', id LIMIT 2", &.{ &.{textValue("integer")}, &.{textValue("real")} } },
        .{ "a IS NULL, 5 FROM t", &.{ &.{ .{ .integer = 0 }, .{ .integer = 5 } }, &.{ one, .{ .integer = 5 } } } },
        .{ "1", &.{&.{one}} },
        .{ "1 LIMIT 1 OFFSET 1", &.{} },
        .{ "a FROM u LIMIT 0", &.{} },
    }) |case| {
        var sql: [128]u8 = undefined;
        try expectRows(case[1], db, try std.fmt.bufPrint(&sql, "SELECT DISTINCT {s}", .{case[0]}));
    }
    try expectFailure(error.Corrupt, db, "SELECT DISTINCT a FROM u");
}

test "query: DISTINCT computes the columns of every row up to the LIMIT, and the ORDER BY only of new rows" {
    var fixture: Fixture = undefined;
    // 1, 1, the smallest integer, and 0.
    try fixture.init(&.{ .{
        .sql = "CREATE TABLE t(a)",
        .node = .{ .rows = &.{ "\x02\x09", "\x02\x09", "\x02\x06\x80\x00\x00\x00\x00\x00\x00\x00", "\x02\x08" } },
    }, .{ .sql = "CREATE TABLE u(a, b COLLATE nope)" } });
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    const one: []const Value = &.{.{ .integer = 1 }};
    try expectRows(&.{one}, db, "SELECT DISTINCT abs(a) FROM t LIMIT 1");
    // Without the DISTINCT, the columns of a row that is skipped are not computed.
    try expectFailure(error.IntegerOverflow, db, "SELECT DISTINCT abs(a) FROM t LIMIT 1 OFFSET 2");
    try expectFailure(error.IntegerOverflow, db, "SELECT DISTINCT abs(a) FROM t ORDER BY +rowid LIMIT 1");
    try expectRows(&.{one}, db, "SELECT DISTINCT 1 FROM t ORDER BY abs(a)");
    try expectFailure(error.IntegerOverflow, db, "SELECT DISTINCT a FROM t ORDER BY abs(a)");
    // The collation of a column is needed, even if there are no rows.
    for ([_][]const u8{ "SELECT DISTINCT b FROM u", "SELECT DISTINCT rowid, a COLLATE nope FROM u LIMIT 0", "SELECT DISTINCT 1 COLLATE nope" }) |sql| {
        errdefer std.debug.print("sql: {s}\n", .{sql});
        try testing.expectError(error.UnknownCollation, db.query(sql));
    }
    try expectRows(&.{}, db, "SELECT b FROM u");
}

test "query: aggregate functions make one row, with the other columns from one row of the table" {
    var fixture: Fixture = undefined;
    // `b`, 7 | `c`, 9 | `C`, 1 | NULL, NULL | `a`, 1
    try fixture.init(&.{ .{
        .sql = "CREATE TABLE t(id INTEGER PRIMARY KEY, a COLLATE nocase, n)",
        .node = .{ .rows = &.{ "\x04\x00\x0f\x01b\x07", "\x04\x00\x0f\x01c\x09", "\x04\x00\x0f\x09C", "\x04\x00\x00\x00", "\x04\x00\x0f\x09a" } },
    }, .{ .sql = "CREATE TABLE u(a, id INTEGER PRIMARY KEY)" }, .{ .sql = "CREATE TABLE v(a)", .node = .index_leaf } });
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    const zero: Value = .{ .integer = 0 };
    const one: Value = .{ .integer = 1 };
    const three: Value = .{ .integer = 3 };
    for ([_]struct { []const u8, []const Value }{
        .{ "count(*), count(), count(a), count(DISTINCT a), sum(n), total(DISTINCT n), avg(n) FROM t", &.{ .{ .integer = 5 }, .{ .integer = 5 }, .{ .integer = 4 }, three, .{ .integer = 18 }, .{ .real = 17 }, .{ .real = 4.5 } } },
        .{ "id, count(*) FROM t", &.{ one, .{ .integer = 5 } } },
        .{ "id, a, max(a) FROM t", &.{ .{ .integer = 2 }, textValue("c"), textValue("c") } },
        .{ "id, a || '!', min(n) FROM t", &.{ three, textValue("C!"), one } },
        // The last one counts, even if it is only in the ORDER BY. The one that was there before does not come again.
        .{ "id, max(n), min(n) FROM t", &.{ three, .{ .integer = 9 }, one } },
        .{ "id, max(n), min(n), MAX(n) FROM t", &.{ three, .{ .integer = 9 }, one, .{ .integer = 9 } } },
        .{ "id, count(*) FROM t ORDER BY max(n)", &.{ .{ .integer = 2 }, .{ .integer = 5 } } },
        // With only NULL, that is the last row.
        .{ "id, max(NULL) FROM t", &.{ .{ .integer = 5 }, .null } },
        .{ "id, max(id) FROM t WHERE n", &.{ .{ .integer = 5 }, .{ .integer = 5 } } },
        .{ "a, min(id) FROM t WHERE id > 1", &.{ textValue("c"), .{ .integer = 2 } } },
        .{ "max(id), n FROM t WHERE id IN (3, 1)", &.{ three, one } },
        .{ "count(*) + 1, sum(n) IS NULL, a, id IS NULL FROM t WHERE id > 9", &.{ one, one, .null, one } },
        .{ "*, count(*) FROM u", &.{ .null, .null, zero } },
        .{ "count(*), max(a) FROM v WHERE 0", &.{ zero, .null } },
        .{ "count(*), sum('2'), max(3)", &.{ one, .{ .integer = 2 }, three } },
        .{ "count(*), sum('2') WHERE 0", &.{ zero, .null } },
        .{ "DISTINCT count(*) FROM t ORDER BY 1 LIMIT 5", &.{.{ .integer = 5 }} },
        .{ "count(*) FROM t WHERE count(*) OR 1", &.{.{ .integer = 5 }} },
        .{ "max(a) = 'C', max(a COLLATE nocase) = 'C' FROM t", &.{ zero, one } },
    }) |case| {
        var sql: [128]u8 = undefined;
        try expectRows(&.{case[1]}, db, try std.fmt.bufPrint(&sql, "SELECT {s}", .{case[0]}));
    }
    // The only row is skipped, or nothing is read at all.
    try expectRows(&.{}, db, "SELECT count(*) FROM t LIMIT 1 OFFSET 1");
    try expectRows(&.{}, db, "SELECT count(*) FROM v LIMIT 0");
    try expectFailure(error.Corrupt, db, "SELECT count(*) FROM v");
}

test "query: group_concat and a DISTINCT join the values of the rows in the order of the table" {
    var fixture: Fixture = undefined;
    // 10, `b`, `-` | 1, `a`, `+` | NULL, `B`, NULL | 10, `A`, `/`
    try fixture.init(&.{.{
        .sql = "CREATE TABLE t(a, c COLLATE nocase, s)",
        .node = .{ .rows = &.{ "\x04\x01\x0f\x0f\x0ab-", "\x04\x09\x0f\x0fa+", "\x04\x00\x0f\x00B", "\x04\x01\x0f\x0f\x0aA/" } },
    }});
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    for ([_]struct { []const u8, []const []const Value }{
        .{ "group_concat(a), group_concat(DISTINCT a), group_concat(a, s) FROM t", &.{&.{ textValue("10,1,10"), textValue("10,1"), textValue("10+1/10") }} },
        .{ "group_concat(c), group_concat(DISTINCT c), count(DISTINCT c) FROM t", &.{&.{ textValue("b,a,B,A"), textValue("b,a"), .{ .integer = 2 } }} },
        .{ "group_concat(a) FROM t WHERE a IS NULL", &.{&.{.null}} },
        .{ "c, group_concat(rowid, '') FROM t GROUP BY c HAVING group_concat(a) IS NOT NULL", &.{ &.{ textValue("a"), textValue("24") }, &.{ textValue("b"), textValue("13") } } },
        // Two calls with other separators are not the same.
        .{ "group_concat(a, 'x') || group_concat(a, 'X') FROM t", &.{&.{textValue("10x1x1010X1X10")}} },
        .{ "group_concat(1, 2)", &.{&.{textValue("1")}} },
    }) |case| {
        const sql = try std.mem.concat(testing.allocator, u8, &.{ "SELECT ", case[0] });
        defer testing.allocator.free(sql);
        try expectRows(case[1], db, sql);
    }
    // The separator is computed even for a value that does not count.
    try expectFailure(error.IntegerOverflow, db, "SELECT group_concat(NULL, " ++ failing ++ ") FROM t");
}

test "query: every aggregate function is computed, but the columns only for the row that is given" {
    var fixture: Fixture = undefined;
    // The largest integer, and 1.
    try fixture.init(&.{ .{ .sql = "CREATE TABLE t(a)", .node = .{ .rows = &.{ "\x02\x06\x7f\xff\xff\xff\xff\xff\xff\xff", "\x02\x09" } } }, .{ .sql = "CREATE TABLE u(a)" } });
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    for ([_][]const u8{
        "SELECT sum(a) FROM t",                            "SELECT 0 AND sum(a) FROM t",             "SELECT sum(a) IN () FROM t",                "SELECT count(*) FROM t ORDER BY sum(a)",
        "SELECT count(*), sum(a) FROM t LIMIT 1 OFFSET 1", "SELECT count(" ++ failing ++ ") FROM t", "SELECT count(*), " ++ failing ++ " FROM u",
    }) |sql| try expectFailure(error.IntegerOverflow, db, sql);
    try expectRows(&.{}, db, "SELECT count(*), " ++ failing ++ " FROM t LIMIT 1 OFFSET 1");
    try expectRows(&.{&.{.{ .integer = 2 }}}, db, "SELECT count(*) FROM t ORDER BY " ++ failing);
    try expectRows(&.{&.{.{ .integer = 0 }}}, db, "SELECT count(" ++ failing ++ ") FROM u");
}

test "query: the smallest or largest rowid alone is found without reading the other rows" {
    var fixture: Fixture = undefined;
    // 1, a row that is damaged, 3, and 4.
    try fixture.init(&.{.{ .sql = "CREATE TABLE t(a)", .node = .{ .rows = &.{ "\x02\x09", "\x7f", "\x02\x01\x03", "\x02\x01\x04" } } }});
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    for ([_]struct { []const u8, i64, i64 }{
        .{ "a, max(rowid) FROM t WHERE a", 4, 4 },
        .{ "a, min(rowid) FROM t WHERE a", 1, 1 },
        .{ "a, max(DISTINCT rowid COLLATE nocase) FROM t WHERE a < 4", 3, 3 },
        .{ "a, max(rowid) FROM t WHERE a AND rowid < 4", 3, 3 },
        .{ "max(rowid), max(rowid) FROM t WHERE a ORDER BY a", 4, 4 },
        .{ "a, min(rowid) FROM t WHERE a AND rowid IN (3, 4)", 3, 3 },
    }) |case| {
        var sql: [128]u8 = undefined;
        try expectRows(&.{&.{ .{ .integer = case[1] }, .{ .integer = case[2] } }}, db, try std.fmt.bufPrint(&sql, "SELECT {s}", .{case[0]}));
    }
    for ([_][]const u8{
        "SELECT a, max(rowid), count(*) FROM t WHERE a",           "SELECT a, max(+rowid) FROM t WHERE a", "SELECT max(rowid) FROM t WHERE a ORDER BY count(*)",
        "SELECT max(rowid) FROM t WHERE a AND rowid IN (1, 2, 4)", "SELECT min(rowid) FROM t WHERE a > 1", "SELECT max(rowid) FROM t WHERE a AND (rowid = 4 OR (rowid = 2 AND a))",
    }) |sql| try expectFailure(error.Corrupt, db, sql);
}

test "query: GROUP BY makes a row of the rows that are the same in its terms" {
    var fixture: Fixture = undefined;
    // 1, 1.0, NULL, `b`, `B`, NULL, and `b `.
    try fixture.init(&.{ .{
        .sql = "CREATE TABLE t(id INTEGER PRIMARY KEY, a COLLATE nocase)",
        .node = .{ .rows = &.{ "\x03\x00\x09", "\x03\x00\x07\x3f\xf0\x00\x00\x00\x00\x00\x00", "\x03\x00\x00", "\x03\x00\x0fb", "\x03\x00\x0fB", "\x03\x00\x00", "\x03\x00\x11b " } },
    }, .{ .sql = "CREATE TABLE u(a)" }, .{ .sql = "CREATE TABLE v(a)", .node = .index_leaf } });
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    const zero: Value = .{ .integer = 0 };
    const one: Value = .{ .integer = 1 };
    const two: Value = .{ .integer = 2 };
    const seven: Value = .{ .integer = 7 };
    const all = [_][]const Value{ &.{ .null, two }, &.{ one, two }, &.{ textValue("b"), two }, &.{ textValue("b "), one } };
    for ([_]struct { []const u8, []const []const Value }{
        .{ "a, count(*) FROM t GROUP BY a", &all },
        .{ "a AS z, count(*) FROM t GROUP BY z", &all },
        .{ "a, count(*) FROM t GROUP BY 1", &all },
        .{ "a, count(*) FROM t GROUP BY a COLLATE rtrim", &.{ all[0], all[1], &.{ textValue("B"), one }, &.{ textValue("b"), two } } },
        .{ "count(*) FROM t GROUP BY a COLLATE binary", &.{ &.{two}, &.{two}, &.{one}, &.{one}, &.{one} } },
        .{ "count(*) FROM t GROUP BY 'a'", &.{&.{seven}} },
        .{ "a FROM t GROUP BY a, id > 5", &.{ &.{.null}, &.{.null}, &.{one}, &.{textValue("b")}, &.{textValue("b ")} } },
        // There are no groups without rows, but without a `GROUP BY` there is one.
        .{ "count(*) FROM u GROUP BY a", &.{} },
        .{ "count(*) FROM u HAVING count(*) = 0", &.{&.{zero}} },
        .{ "count(*) FROM u HAVING count(*) > 0", &.{} },
        .{ "count(*) FROM v WHERE 0 GROUP BY a", &.{} },
        .{ "1, count(*) GROUP BY 1", &.{&.{ one, one }} },
        .{ "1 WHERE 0 GROUP BY 1", &.{} },
        // The order and the limit see the groups.
        .{ "a, count(*) FROM t GROUP BY a ORDER BY a DESC", &.{ all[3], all[2], all[1], all[0] } },
        .{ "a, count(*) FROM t GROUP BY a ORDER BY a NULLS LAST LIMIT 3", &.{ all[1], all[2], all[3] } },
        .{ "a, count(*) FROM t GROUP BY a ORDER BY count(*), a DESC LIMIT 2 OFFSET 1", &.{ all[2], all[1] } },
        .{ "a, count(*) FROM t GROUP BY a LIMIT 1 OFFSET 2", &.{all[2]} },
        .{ "a, count(*) FROM v GROUP BY a LIMIT 0", &.{} },
        .{ "DISTINCT count(*) FROM t GROUP BY a", &.{ &.{two}, &.{one} } },
        .{ "DISTINCT count(*) FROM t GROUP BY a LIMIT 2 OFFSET 1", &.{&.{one}} },
        // The value of a term is that of the first row, but a column is from the row with the largest value.
        .{ "+a, a, max(id) FROM t WHERE id IN (4, 5) GROUP BY 1", &.{&.{ textValue("b"), textValue("B"), .{ .integer = 5 } }} },
        .{ "+a, +a, max(id) FROM t WHERE id IN (4, 5) GROUP BY +a", &.{&.{ textValue("B"), textValue("b"), .{ .integer = 5 } }} },
        // A condition on a term can leave out rows, and one on a group cannot.
        .{ "a, count(*) FROM t GROUP BY a HAVING count(*) = 1", all[3..] },
        .{ "a, count(*) FROM t GROUP BY a HAVING a = 'B'", all[2..3] },
        .{ "a, count(*) FROM t GROUP BY a HAVING NULL", &.{} },
        .{ "a, count(*) FROM t GROUP BY a HAVING id > 3 AND count(*)", all[2..] },
        .{ "id, count(*) FROM t GROUP BY id HAVING id > 6", &.{&.{ seven, one }} },
        .{ "id FROM t GROUP BY a, id ORDER BY id DESC LIMIT 1", &.{&.{seven}} },
    }) |case| {
        var sql: [128]u8 = undefined;
        try expectRows(case[1], db, try std.fmt.bufPrint(&sql, "SELECT {s}", .{case[0]}));
    }
    try expectFailure(error.Corrupt, db, "SELECT 1 FROM v GROUP BY a");
}

test "query: a mistake in the argument of a function is noticed only when its group is needed" {
    var fixture: Fixture = undefined;
    // `a` is 2, 1, 0, and 1. `b` is 1, 1, the smallest integer, and 1.
    try fixture.init(&.{.{
        .sql = "CREATE TABLE t(a, b)",
        .node = .{ .rows = &.{ "\x03\x01\x09\x02", "\x03\x09\x09", "\x03\x08\x06\x80\x00\x00\x00\x00\x00\x00\x00", "\x03\x09\x09" } },
    }});
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    const one: []const Value = &.{.{ .integer = 1 }};
    const two: []const Value = &.{.{ .integer = 2 }};
    try expectFailure(error.IntegerOverflow, db, "SELECT sum(abs(b)) FROM t GROUP BY a");
    try expectFailure(error.IntegerOverflow, db, "SELECT count(*) FROM t GROUP BY a HAVING 0 AND sum(abs(b))");
    try expectFailure(error.IntegerOverflow, db, "SELECT sum(abs(b)) FROM t GROUP BY a ORDER BY count(*) DESC LIMIT 1");
    try expectRows(&.{ one, two }, db, "SELECT sum(abs(b)) FROM t GROUP BY a ORDER BY a DESC LIMIT 2");
    try expectRows(&.{ two, one }, db, "SELECT sum(abs(b)) FROM t GROUP BY a HAVING a > 0");
    // The groups before it are given.
    var rows = try db.query("SELECT sum(abs(b)) FROM t GROUP BY a ORDER BY a DESC");
    defer rows.deinit();
    for ([_][]const Value{ one, two }) |row| try testing.expectEqualDeep(@as(?[]const Value, row), try rows.next());
    for (0..2) |_| try testing.expectError(error.IntegerOverflow, rows.next());
    // The terms are computed for every row first.
    try expectFailure(error.IntegerOverflow, db, "SELECT 1 FROM t GROUP BY abs(b) LIMIT 1");
}

test "query: groups by the rowid are given before the rest of the table is read" {
    var fixture: Fixture = undefined;
    // 1, 2, a row that is damaged, 4, and 5.
    try fixture.init(&.{.{
        .sql = "CREATE TABLE t(id INTEGER PRIMARY KEY, a)",
        .node = .{ .rows = &.{ "\x03\x00\x09", "\x03\x00\x01\x02", "\x7f", "\x03\x00\x01\x04", "\x03\x00\x01\x05" } },
    }});
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    const one: []const Value = &.{.{ .integer = 1 }};
    const four: []const Value = &.{.{ .integer = 4 }};
    const five: []const Value = &.{.{ .integer = 5 }};
    try expectRows(&.{one}, db, "SELECT sum(a) FROM t GROUP BY id LIMIT 1");
    try expectRows(&.{one}, db, "SELECT sum(a) FROM t GROUP BY a, rowid LIMIT 1");
    try expectRows(&.{five}, db, "SELECT sum(a) FROM t GROUP BY id ORDER BY id DESC LIMIT 1");
    try expectRows(&.{ four, five }, db, "SELECT a FROM t GROUP BY id HAVING id > 3");
    // These need every row.
    try expectFailure(error.Corrupt, db, "SELECT a FROM t GROUP BY a LIMIT 1");
    try expectFailure(error.Corrupt, db, "SELECT a FROM t GROUP BY id ORDER BY a LIMIT 1");
    try expectFailure(error.Corrupt, db, "SELECT max(id) FROM t WHERE a HAVING 1");
}

fn readGroups(gpa: Allocator, file: Storage) !void {
    const db: *Database = try .open(gpa, file, .{});
    defer db.close();
    defer testing.expectEqual(.none, WatchedLock.level) catch @panic("a lock is left");
    for ([_]struct { []const u8, []const []const u8 }{
        .{ "SELECT s || '!', max(s), count(DISTINCT s) FROM t GROUP BY s COLLATE nocase HAVING count(*) || '' > '0'", &.{ "1!", "2!", "b!" } },
        .{ "SELECT DISTINCT max(s || '?') FROM t GROUP BY s COLLATE nocase, 'x' || '' ORDER BY s || '' DESC LIMIT 2", &.{ "b?", "2?" } },
        .{ "SELECT s || '!', max(s) FROM t GROUP BY rowid, s || '' HAVING s || '' <> '2'", &.{ "1!", "b!", "B!" } },
    }) |case| {
        var rows = try db.query(case[0]);
        defer rows.deinit();
        for (case[1]) |text| try testing.expectEqualStrings(text, (try rows.next()).?[0].text.bytes);
        for (0..2) |_| try testing.expectEqual(null, try rows.next());
    }
}

test "query: failed reads and running out of memory with groups are reported without a leak or a lock" {
    var fixture: Fixture = undefined;
    // `2`, `1`, `b`, and `B`.
    try fixture.init(&.{.{ .sql = "CREATE TABLE t(s)", .node = .{ .rows = &.{ "\x02\x0f2", "\x02\x0f1", "\x02\x0fb", "\x02\x0fB" } } }});
    defer fixture.deinit();
    try testing.checkAllAllocationFailures(testing.allocator, readGroups, .{WatchedLock.wrap(fixture.file)});
    for (1..5) |n| {
        var fault: FaultStorage = .init(testing.allocator, .{ .n = n, .options = .{ .op = .read } });
        const file = try fault.wrap(try fixture.mem.open());
        defer file.close();
        try testing.expectError(error.InputOutput, readGroups(testing.allocator, WatchedLock.wrap(file)));
    }
}

fn readAggregates(gpa: Allocator, file: Storage) !void {
    const db: *Database = try .open(gpa, file, .{});
    defer db.close();
    defer testing.expectEqual(.none, WatchedLock.level) catch @panic("a lock is left");
    var rows = try db.query("SELECT s || '?', max(s) || '!', count(DISTINCT s COLLATE nocase), min(s) FROM t WHERE s ORDER BY total(s)");
    defer rows.deinit();
    const row = (try rows.next()).?;
    for ([_][]const u8{ "1?", "2b!" }, row[0..2]) |text, value| try testing.expectEqualStrings(text, value.text.bytes);
    try testing.expectEqual(3, row[2].integer);
    for (0..2) |_| try testing.expectEqual(null, try rows.next());
}

test "query: failed reads and running out of memory in an aggregate function are reported without a leak or a lock" {
    var fixture: Fixture = undefined;
    // `2`, `1`, `2b`, and `2B`.
    try fixture.init(&.{.{ .sql = "CREATE TABLE t(s)", .node = .{ .rows = &.{ "\x02\x0f2", "\x02\x0f1", "\x02\x112b", "\x02\x112B" } } }});
    defer fixture.deinit();
    try testing.checkAllAllocationFailures(testing.allocator, readAggregates, .{WatchedLock.wrap(fixture.file)});
    for (1..6) |n| {
        var fault: FaultStorage = .init(testing.allocator, .{ .n = n, .options = .{ .op = .read } });
        const file = try fault.wrap(try fixture.mem.open());
        defer file.close();
        const result = readAggregates(testing.allocator, WatchedLock.wrap(file));
        if (n < 5) try testing.expectError(error.InputOutput, result) else try result;
    }
}

fn readDistinct(gpa: Allocator, file: Storage) !void {
    const db: *Database = try .open(gpa, file, .{});
    defer db.close();
    for ([_]struct { []const u8, []const []const u8 }{
        .{ "SELECT DISTINCT s || '!' COLLATE nocase FROM t", &.{ "C!", "b!" } },
        .{ "SELECT DISTINCT s || '!' COLLATE nocase FROM t ORDER BY s", &.{ "C!", "b!" } },
    }) |case| {
        var rows = try db.query(case[0]);
        defer rows.deinit();
        for (case[1]) |text| try testing.expectEqualStrings(text, (try rows.next()).?[0].text.bytes);
        try testing.expectEqual(null, try rows.next());
    }
}

test "query: running out of memory in a DISTINCT is reported without a leak" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{.{ .sql = "CREATE TABLE t(s)", .node = .{ .rows = &.{ "\x02\x0fC", "\x02\x0fb", "\x02\x0fB" } } }});
    defer fixture.deinit();
    try testing.checkAllAllocationFailures(testing.allocator, readDistinct, .{fixture.file});
}

fn readSorted(gpa: Allocator, file: Storage) !void {
    const db: *Database = try .open(gpa, file, .{});
    defer db.close();
    for ([_]struct { []const u8, []const []const u8 }{
        .{ "SELECT s || '!' FROM t ORDER BY s COLLATE nocase, -rowid", &.{ "A!", "b!", "C!" } },
        .{ "SELECT s || '!' FROM t ORDER BY s COLLATE nocase LIMIT 1 OFFSET 1", &.{"b!"} },
    }) |case| {
        var rows = try db.query(case[0]);
        defer rows.deinit();
        for (case[1]) |text| try testing.expectEqualStrings(text, (try rows.next()).?[0].text.bytes);
        try testing.expectEqual(null, try rows.next());
    }
}

test "query: running out of memory while sorting is reported without a leak" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{.{ .sql = "CREATE TABLE t(s)", .node = .{ .rows = &.{ "\x02\x0fC", "\x02\x0fb", "\x02\x0fA" } } }});
    defer fixture.deinit();
    try testing.checkAllAllocationFailures(testing.allocator, readSorted, .{fixture.file});
}

fn readLimited(gpa: Allocator, file: Storage) !void {
    const db: *Database = try .open(gpa, file, .{});
    defer db.close();
    var rows = try db.query("SELECT a FROM t LIMIT '1' || '' OFFSET '1' || ''");
    defer rows.deinit();
    try testing.expectEqualDeep(@as(?[]const Value, &.{.{ .integer = 0 }}), try rows.next());
    for (0..2) |_| try testing.expectEqual(null, try rows.next());
}

test "query: running out of memory in a LIMIT or OFFSET is reported without a leak" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{.{ .sql = "CREATE TABLE t(a)", .node = .{ .rows = &.{ "\x02\x09", "\x02\x08", "\x02\x09" } } }});
    defer fixture.deinit();
    try testing.checkAllAllocationFailures(testing.allocator, readLimited, .{fixture.file});
}

test "query: joined tables give a row for each pair of rows that the conditions keep" {
    var fixture: Fixture = undefined;
    // 1, 2, and NULL, and then 2, 1, and 2.
    try fixture.init(&.{
        .{ .sql = "CREATE TABLE t(a)", .node = .{ .rows = &.{ "\x02\x09", "\x02\x01\x02", "\x02\x00" } } },
        .{ .sql = "CREATE TABLE u(b)", .node = .{ .rows = &.{ "\x02\x01\x02", "\x02\x09", "\x02\x01\x02" } } },
    });
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    const one: Value = .{ .integer = 1 };
    const two: Value = .{ .integer = 2 };
    const three: Value = .{ .integer = 3 };
    // The order is that of the first table, and then that of the second one.
    for ([_][]const u8{
        "SELECT a, b, t.rowid FROM t, u WHERE a = b",        "SELECT a, b, t.rowid FROM t JOIN u ON a = b",                               "SELECT a, b, t.rowid FROM t INNER JOIN u ON b = a WHERE u.rowid",
        "SELECT a, b, t.rowid FROM t CROSS JOIN u ON a = b", "SELECT t.a, b, t.rowid FROM t, u ON 1 JOIN t y ON y.rowid = 3 AND t.a = b",
    }) |sql| try expectRows(&.{ &.{ one, one, one }, &.{ two, two, two }, &.{ two, two, two } }, db, sql);
    // A condition can use a table that is joined later.
    try expectRows(&.{&.{ one, three }}, db, "SELECT t.a, y.rowid FROM t JOIN u ON y.rowid = 3 AND t.a = b JOIN t y WHERE b = 1");
    try expectRows(&.{&.{.{ .integer = 9 }}}, db, "SELECT count(*) FROM t, u");
    try expectRows(&.{&.{.{ .integer = 0 }}}, db, "SELECT count(*) FROM t JOIN u ON 0");
    try expectRows(&.{ &.{ two, two }, &.{ one, one } }, db, "SELECT a, count(*) FROM t, u WHERE a = b GROUP BY a ORDER BY a DESC");
    try expectRows(&.{ &.{ one, one }, &.{ two, two } }, db, "SELECT DISTINCT a, b FROM t, u WHERE a = b");
    try expectRows(&.{ &.{ two, three }, &.{ two, one } }, db, "SELECT t.rowid, u.rowid FROM t, u WHERE t.rowid < 3 AND b = 2 ORDER BY t.rowid DESC, u.rowid DESC LIMIT 2");
    // The rowid of one table does not tell its rows apart from those with other rows of the second table.
    try expectRows(&.{ &.{ one, three }, &.{ two, three } }, db, "SELECT t.rowid, count(*) FROM t, u WHERE t.rowid < 3 GROUP BY t.rowid");
    try expectRows(&.{&.{ three, one }}, db, "SELECT max(t.rowid), u.rowid FROM t, u");
}

test "query: a later table is not read if the conditions leave out every row of the earlier ones" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{
        .{ .sql = "CREATE TABLE t(a)", .node = .{ .rows = &.{ "\x02\x09", "\x02\x08" } } },
        .{ .sql = "CREATE TABLE u(a)" },
        .{ .sql = "CREATE TABLE v(a)", .node = .index_leaf },
    });
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    // `u` has no rows, and `v` cannot be read.
    for ([_][]const u8{
        "SELECT * FROM t, v WHERE t.a > 1",            "SELECT * FROM t JOIN v ON t.a > 1",                    "SELECT * FROM t JOIN v ON t.a = v.a AND t.a > 1", "SELECT * FROM t CROSS JOIN v WHERE v.a = t.a AND t.a IS NULL",
        "SELECT * FROM t, v WHERE t.rowid = 3",        "SELECT * FROM t, v WHERE t.a > 1 AND v.rowid = 1",     "SELECT * FROM u, v",                              "SELECT * FROM t, u, v",
        "SELECT * FROM t JOIN v ON 0",                 "SELECT * FROM v, t WHERE 0.0",                         "SELECT * FROM t, t y, v WHERE t.a = y.a + 2",     "SELECT v.a FROM t, v WHERE t.a > 1 ORDER BY v.a",
        "SELECT DISTINCT v.a FROM t, v WHERE t.a > 1", "SELECT count(*) FROM t, v WHERE t.a > 1 GROUP BY v.a", "SELECT * FROM t, v LIMIT 0",
    }) |sql| try expectRows(&.{}, db, sql);
    try expectRows(&.{&.{ .{ .integer = 0 }, .null }}, db, "SELECT count(*), max(v.a) FROM t, v WHERE t.a > 1");
    // One row is enough to need the next table.
    for ([_][]const u8{ "SELECT 1 FROM t, v", "SELECT 1 FROM t, v WHERE t.a = 0", "SELECT 1 FROM t JOIN v ON t.a = v.a", "SELECT 1 FROM v, t WHERE t.a > 1" }) |sql| try expectFailure(error.Corrupt, db, sql);
}

test "query: what a later table needs is computed or read only once there is a row before it" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{
        .{ .sql = "CREATE TABLE t(a, d DEFAULT CURRENT_TIME)", .node = .{ .rows = &.{ "\x02\x09", "\x02\x08" } } },
        .{ .sql = "CREATE TABLE u(a)" },
    });
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    // The value for the rowid is refused when it is computed.
    try expectRows(&.{}, db, "SELECT 1 FROM u CROSS JOIN t WHERE t.rowid = " ++ failing);
    try expectRows(&.{}, db, "SELECT 1 FROM t CROSS JOIN t y WHERE t.a > 1 AND y.rowid = " ++ failing);
    try expectFailure(error.IntegerOverflow, db, "SELECT 1 FROM t CROSS JOIN t y WHERE y.rowid = " ++ failing);
    // The value of `d` is not known. Without a row that the first condition keeps, it is not read.
    try expectRows(&.{}, db, "SELECT 1 FROM t, t y WHERE t.a > 1 AND t.d = y.a");
    try expectFailure(error.Unsupported, db, "SELECT 1 FROM t, t y WHERE t.a = 1 AND t.d = y.a");
    // The rows are in the order of the two rowids already, so the ones after the `LIMIT` are not computed.
    try expectRows(&.{&.{.{ .integer = 1 }}}, db, "SELECT CASE WHEN t.rowid = 2 AND y.rowid = 1 THEN 1 ELSE abs(-9223372036854775808 + 0 * y.a) END FROM t, t y ORDER BY t.rowid DESC, y.rowid LIMIT 1");
}

test "query: a few small tables cannot use up the memory when they are joined" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{.{ .sql = "CREATE TABLE t(a)", .node = .{ .rows = &.{ "\x02\x09", "\x02\x08", "\x02\x00" } } }});
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{ .max_held = 64 * 1024 });
    defer db.close();
    // 3 to the power of 8 rows.
    const from = " FROM t, t b, t c, t d, t e, t f, t g, t h";
    try expectRows(&.{&.{.{ .integer = 6561 }}}, db, "SELECT count(*)" ++ from);
    try expectRows(&.{&.{.null}}, db, "SELECT t.a" ++ from ++ " ORDER BY h.a, t.a LIMIT 1");
    try expectFailure(error.TooBig, db, "SELECT t.a" ++ from ++ " ORDER BY h.a");
}

fn readJoined(gpa: Allocator, file: Storage) !void {
    const db: *Database = try .open(gpa, file, .{});
    defer db.close();
    defer testing.expectEqual(.none, WatchedLock.level) catch @panic("a lock is left");
    for ([_]struct { []const u8, []const []const u8 }{
        .{ "SELECT t.s || u.s FROM t JOIN u ON t.s || '' < u.s COLLATE nocase WHERE u.rowid IN (1, 2)", &.{ "Ab", "AC" } },
        .{ "SELECT t.s || u.s FROM t, u WHERE t.s <> 'x' ORDER BY u.s, t.s LIMIT 2", &.{ "AC", "cC" } },
        .{ "SELECT group_concat(t.s, u.s) FROM t, u GROUP BY t.s", &.{ "ACAdA", "cCcdc" } },
    }) |case| {
        var rows = try db.query(case[0]);
        defer rows.deinit();
        for (case[1]) |text| try testing.expectEqualStrings(text, (try rows.next()).?[0].text.bytes);
        try testing.expectEqual(null, try rows.next());
    }
}

test "query: failed reads and running out of memory in a join are reported without a leak or a lock" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{
        .{ .sql = "CREATE TABLE t(s)", .node = .{ .rows = &.{ "\x02\x0fA", "\x02\x0fc" } } },
        .{ .sql = "CREATE TABLE u(s)", .node = .{ .rows = &.{ "\x02\x0fb", "\x02\x0fC", "\x02\x0fd" } } },
    });
    defer fixture.deinit();
    try testing.checkAllAllocationFailures(testing.allocator, readJoined, .{WatchedLock.wrap(fixture.file)});
    // The header, page 1, and for the first statement the header again, page 2, and page 3.
    for (1..6) |n| {
        var fault: FaultStorage = .init(testing.allocator, .{ .n = n, .options = .{ .op = .read } });
        const file = try fault.wrap(try fixture.mem.open());
        defer file.close();
        try testing.expectError(error.InputOutput, readJoined(testing.allocator, WatchedLock.wrap(file)));
    }
}

test "query: a LEFT JOIN gives a row of NULLs if no row of the table matches" {
    var fixture: Fixture = undefined;
    // 1, 2, and NULL. Then 2, 1, and 2.
    try fixture.init(&.{
        .{ .sql = "CREATE TABLE t(a)", .node = .{ .rows = &.{ "\x02\x09", "\x02\x01\x02", "\x02\x00" } } },
        .{ .sql = "CREATE TABLE u(a, r REAL DEFAULT 5)", .node = .{ .rows = &.{ "\x02\x01\x02", "\x02\x09", "\x02\x01\x02" } } },
        .{ .sql = "CREATE TABLE v(a)" },
    });
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    const one: Value = .{ .integer = 1 };
    const two: Value = .{ .integer = 2 };
    const three: Value = .{ .integer = 3 };
    const five: Value = .{ .real = 5 };
    const matched = [_][]const Value{ &.{ one, two, five }, &.{ two, one, five }, &.{ two, three, five } };
    const all = matched ++ [_][]const Value{&.{ three, .null, .null }};
    for ([_][]const u8{ "ON t.a = u.a", "USING (a)", "ON t.a = u.a WHERE t.rowid", "USING (a) ORDER BY t.rowid, u.rowid" }) |join| {
        const sql = try std.mem.concat(testing.allocator, u8, &.{ "SELECT t.rowid, u.rowid, r FROM t LEFT JOIN u ", join });
        defer testing.allocator.free(sql);
        try expectRows(&all, db, sql);
    }
    try expectRows(all[3..], db, "SELECT t.rowid, u.rowid, r FROM t NATURAL LEFT JOIN u WHERE u.rowid IS NULL");
    try expectRows(&matched, db, "SELECT t.rowid, u.rowid, r FROM t LEFT JOIN u USING (a) WHERE u.rowid > 0");
    try expectRows(&matched, db, "SELECT t.rowid, u.rowid, r FROM t JOIN u USING (a)");
    // The condition on the first table leaves out none of its rows.
    try expectRows(&.{ &.{ one, .null }, &.{ two, one }, &.{ two, two }, &.{ two, three }, &.{ three, .null } }, db, "SELECT t.rowid, u.rowid FROM t LEFT JOIN u ON t.rowid = 2");
    // The table is started again for each row of the ones before it, from its end if that is the order.
    try expectRows(&.{ &.{ three, .null }, &.{ two, three }, &.{ two, one }, &.{ one, two } }, db, "SELECT t.rowid, u.rowid FROM t LEFT JOIN u USING (a) ORDER BY t.rowid DESC, u.rowid DESC");
    try expectRows(&.{ &.{ one, two }, &.{ two, two }, &.{ three, two } }, db, "SELECT t.rowid, u.rowid FROM t LEFT JOIN u ON u.rowid = 2");
    // An empty table, and one after it.
    try expectRows(&.{ &.{ one, .null, two }, &.{ two, .null, two }, &.{ three, .null, two } }, db, "SELECT t.rowid, v.rowid, u.rowid FROM t LEFT JOIN v LEFT JOIN u ON v.a IS NULL AND u.a = 1");
    try expectRows(&.{}, db, "SELECT * FROM v LEFT JOIN t");
    try expectRows(&.{&.{ .{ .integer = 0 }, three, .null }}, db, "SELECT count(v.rowid), count(*), max(v.a) FROM t LEFT JOIN v ON v.a = t.a");
    // A `*` has a shared column only once.
    try expectRows(&.{&.{ one, five, .null }}, db, "SELECT *, v.a FROM t JOIN u USING (a) LEFT JOIN v USING (a) WHERE a = 1");
}

test "query: of the table of a LEFT JOIN, only what its conditions need is read" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{
        .{ .sql = "CREATE TABLE t(a, d DEFAULT CURRENT_TIME)", .node = .{ .rows = &.{ "\x02\x09", "\x02\x08" } } },
        .{ .sql = "CREATE TABLE u(a)" },
        .{ .sql = "CREATE TABLE v(a)", .node = .index_leaf },
    });
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    const nulls: []const []const Value = &.{ &.{.null}, &.{.null} };
    // `u` has no rows, and `v` cannot be read.
    for ([_][]const u8{ "SELECT v.a FROM u LEFT JOIN v", "SELECT v.a FROM t LEFT JOIN v WHERE t.a > 1" }) |sql| try expectRows(&.{}, db, sql);
    try expectFailure(error.Corrupt, db, "SELECT 1 FROM t LEFT JOIN v ON 0");
    // The value of `d` is not known. It is not needed for a row that does not match, or for the row of NULLs.
    try expectRows(nulls, db, "SELECT y.d FROM t LEFT JOIN t y ON y.a > 1");
    try expectRows(nulls, db, "SELECT y.a FROM t LEFT JOIN t y ON y.a > 1 WHERE y.d IS NULL ORDER BY y.d");
    try expectFailure(error.Unsupported, db, "SELECT y.a FROM t LEFT JOIN t y ON y.a = 1 WHERE y.d IS NULL");
    try expectFailure(error.Unsupported, db, "SELECT y.a FROM t LEFT JOIN t y ON y.d");
    // Only the rows with these rowids are read, also if the `WHERE` limits them.
    for ([_][]const u8{ "ON y.rowid = 9 AND y.d", "ON y.rowid IN (7, 8) AND y.d", "ON y.rowid > 2 AND y.d" }) |join| {
        const sql = try std.mem.concat(testing.allocator, u8, &.{ "SELECT y.a FROM t LEFT JOIN t y ", join });
        defer testing.allocator.free(sql);
        try expectRows(nulls, db, sql);
    }
    try expectRows(&.{}, db, "SELECT y.a FROM t LEFT JOIN t y ON y.d WHERE y.rowid = 9");
    // Here another row could match, so all of them are read.
    try expectFailure(error.Unsupported, db, "SELECT y.a FROM t LEFT JOIN t y ON y.d WHERE y.rowid IS 9");
}

fn readLeftJoined(gpa: Allocator, file: Storage) !void {
    const db: *Database = try .open(gpa, file, .{});
    defer db.close();
    defer testing.expectEqual(.none, WatchedLock.level) catch @panic("a lock is left");
    for ([_]struct { []const u8, []const ?[]const u8 }{
        .{ "SELECT t.s || u.s FROM t LEFT JOIN u ON t.s || '' < u.s COLLATE nocase AND u.rowid IN (1, 2) WHERE u.s IS NOT 'b'", &.{ "AC", null } },
        .{ "SELECT t.s || u.s FROM t LEFT JOIN u ON u.rowid = (t.rowid * 2) || '' AND u.s || t.s <> 'x' ORDER BY u.s || t.s", &.{ null, "AC" } },
        .{ "SELECT u.s FROM t LEFT JOIN u USING (s) LEFT JOIN u y ON y.s = 'b' ORDER BY y.s || t.s", &.{ null, null } },
    }) |case| {
        var rows = try db.query(case[0]);
        defer rows.deinit();
        for (case[1]) |expected| {
            const value = (try rows.next()).?[0];
            if (expected) |text| try testing.expectEqualStrings(text, value.text.bytes) else try testing.expectEqual(.null, value);
        }
        try testing.expectEqual(null, try rows.next());
    }
}

test "query: failed reads and running out of memory in a LEFT JOIN are reported without a leak or a lock" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{
        .{ .sql = "CREATE TABLE t(s)", .node = .{ .rows = &.{ "\x02\x0fA", "\x02\x0fc" } } },
        .{ .sql = "CREATE TABLE u(s)", .node = .{ .rows = &.{ "\x02\x0fb", "\x02\x0fC", "\x02\x0fd" } } },
    });
    defer fixture.deinit();
    try testing.checkAllAllocationFailures(testing.allocator, readLeftJoined, .{WatchedLock.wrap(fixture.file)});
    // The header, page 1, and for the first statement the header again, page 2, and page 3.
    for (1..6) |n| {
        var fault: FaultStorage = .init(testing.allocator, .{ .n = n, .options = .{ .op = .read } });
        const file = try fault.wrap(try fixture.mem.open());
        defer file.close();
        try testing.expectError(error.InputOutput, readLeftJoined(testing.allocator, WatchedLock.wrap(file)));
    }
}

test "query: a row whose rowid comes from an earlier table is found without reading the others" {
    var fixture: Fixture = undefined;
    // 1, 3, NULL, and 'x'. Then 1, a row that is damaged, 3, and 4.
    try fixture.init(&.{
        .{ .sql = "CREATE TABLE t(a)", .node = .{ .rows = &.{ "\x02\x09", "\x02\x01\x03", "\x02\x00", "\x02\x0fx" } } },
        .{ .sql = "CREATE TABLE u(a)", .node = .{ .rows = &.{ "\x02\x09", "\x7f", "\x02\x01\x03", "\x02\x01\x04" } } },
        .{ .sql = "CREATE TABLE v(a)" },
        .{ .sql = "CREATE TABLE w(a)", .node = .index_leaf },
    });
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    const one: Value = .{ .integer = 1 };
    const two: Value = .{ .integer = 2 };
    const three: Value = .{ .integer = 3 };
    const four: Value = .{ .integer = 4 };
    const matched = [_][]const Value{ &.{ one, one }, &.{ two, three } };
    const all = matched ++ [_][]const Value{ &.{ three, .null }, &.{ four, .null } };
    for ([_][]const u8{ "t.a = u.rowid", "u.rowid = t.a", "u.rowid IS t.a", "u.rowid = t.a || ''", "u.a = t.a AND u.rowid = t.a", "u.rowid > 0 AND u.rowid = t.a AND u.a > 0", "u.rowid COLLATE nocase = t.a", "u.rowid = t.rowid * 2 - 1 AND t.rowid < 3" }) |condition| {
        for ([_][]const u8{ "JOIN", "LEFT JOIN" }, [_][]const []const Value{ &matched, &all }) |join, expected| {
            var sql: [160]u8 = undefined;
            errdefer std.debug.print("{s} ON {s}\n", .{ join, condition });
            try expectRows(expected, db, try std.fmt.bufPrint(&sql, "SELECT t.rowid, u.a FROM t {s} u ON {s}", .{ join, condition }));
        }
    }
    try expectRows(&.{ &.{ two, three }, &.{ one, one } }, db, "SELECT t.rowid, u.a FROM t, u WHERE u.rowid = t.a ORDER BY t.rowid DESC, u.rowid DESC");
    // Without a value that can be a rowid, no page of the table is read.
    try expectRows(&.{}, db, "SELECT 1 FROM t JOIN w ON w.rowid = t.a || 'x'");
    try expectRows(&.{&.{.null}}, db, "SELECT w.a FROM t LEFT JOIN w ON w.rowid = t.a + 0.5 LIMIT 1");
    try expectFailure(error.Corrupt, db, "SELECT 1 FROM t JOIN w ON w.rowid = t.a");
    // Here every row is read, because the value is not known before, or is not for the rowid alone.
    for ([_][]const u8{ "u.rowid = t.a + 0 * u.a", "+u.rowid = t.a AND u.a", "u.a = t.a", "u.rowid = t.a OR u.a = 1", "u.rowid IS NOT t.a AND u.a" }) |condition| {
        var sql: [128]u8 = undefined;
        errdefer std.debug.print("condition: {s}\n", .{condition});
        var rows = try db.query(try std.fmt.bufPrint(&sql, "SELECT u.a FROM t JOIN u ON {s}", .{condition}));
        defer rows.deinit();
        const result = while (rows.next()) |row| {
            if (row == null) break {};
        } else |err| err;
        try testing.expectError(error.Corrupt, result);
    }
    // The value is computed for each row before it, even if the table has no rows.
    const refused = "abs(-9223372036854775808 + 0 * t.a)";
    for ([_][]const u8{ "JOIN", "LEFT JOIN" }) |join| {
        var sql: [160]u8 = undefined;
        try expectFailure(error.IntegerOverflow, db, try std.fmt.bufPrint(&sql, "SELECT v.a FROM t {s} v ON v.rowid = {s}", .{ join, refused }));
    }
    try expectRows(&.{}, db, "SELECT 1 FROM v JOIN t ON t.rowid = abs(-9223372036854775808 + 0 * v.a)");
    // With a third table that is empty, sqlite3 reads nothing.
    try expectRows(&.{}, db, "SELECT 1 FROM t CROSS JOIN t y CROSS JOIN v ON v.rowid = " ++ refused);
    try expectFailure(error.IntegerOverflow, db, "SELECT 1 FROM t CROSS JOIN t y LEFT JOIN v ON v.rowid = " ++ refused);
    // A failure while it is looked up whether that table is empty is not hidden.
    try expectFailure(error.Corrupt, db, "SELECT 1 FROM t CROSS JOIN t y ON y.rowid = " ++ refused ++ " CROSS JOIN w");
}

test "query: a RIGHT JOIN gives the rows that never matched after all others" {
    var fixture: Fixture = undefined;
    // 1, 2, and NULL. Then 2, 1, 2, and 3.
    try fixture.init(&.{
        .{ .sql = "CREATE TABLE t(a)", .node = .{ .rows = &.{ "\x02\x09", "\x02\x01\x02", "\x02\x00" } } },
        .{ .sql = "CREATE TABLE u(a, r REAL DEFAULT 5)", .node = .{ .rows = &.{ "\x02\x01\x02", "\x02\x09", "\x02\x01\x02", "\x02\x01\x03" } } },
        .{ .sql = "CREATE TABLE v(a)" },
    });
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    const one: Value = .{ .integer = 1 };
    const two: Value = .{ .integer = 2 };
    const three: Value = .{ .integer = 3 };
    const four: Value = .{ .integer = 4 };
    const matched = [_][]const Value{ &.{ one, two }, &.{ two, one }, &.{ two, three } };
    const right = matched ++ [_][]const Value{&.{ .null, four }};
    const full = matched ++ [_][]const Value{ &.{ three, .null }, &.{ .null, four } };
    const ids = "SELECT t.rowid, u.rowid FROM t ";
    for ([_][]const u8{ "RIGHT JOIN u ON t.a = u.a", "RIGHT JOIN u USING (a)", "NATURAL RIGHT JOIN u WHERE u.rowid > 0", "FULL JOIN u USING (a) WHERE u.rowid > 0" }) |join| {
        const sql = try std.mem.concat(testing.allocator, u8, &.{ ids, join });
        defer testing.allocator.free(sql);
        try expectRows(&right, db, sql);
    }
    try expectRows(&full, db, ids ++ "FULL JOIN u ON t.a = u.a");
    // The `WHERE` sees the rows of NULLs too.
    try expectRows(right[3..], db, ids ++ "RIGHT JOIN u USING (a) WHERE t.rowid IS NULL");
    try expectRows(&matched, db, ids ++ "FULL JOIN u USING (a) WHERE t.rowid + u.rowid");
    try expectRows(full[3..], db, ids ++ "FULL JOIN u USING (a) WHERE coalesce(t.rowid, 0) <> coalesce(u.rowid, 0) AND t.a || u.a IS NULL");
    // Neither the rowids nor the order of the first table give the order of the answer.
    try expectRows(&.{ &.{ .null, four }, &.{ one, two }, &.{ two, one }, &.{ two, three } }, db, ids ++ "RIGHT JOIN u USING (a) ORDER BY t.rowid, u.rowid");
    try expectRows(&.{ &.{ .null, one }, &.{ .null, two }, &.{ .null, three }, &.{ .null, four } }, db, ids ++ "RIGHT JOIN u ON 0");
    // The value of a shared column is that of the side that has a row.
    try expectRows(&.{ &.{ one, one }, &.{ two, two }, &.{ two, two }, &.{ .null, .null }, &.{ three, .null } }, db, "SELECT a, t.a FROM t FULL JOIN u USING (a)");
    // Empty tables.
    try expectRows(&.{ &.{ one, .null }, &.{ two, .null }, &.{ three, .null } }, db, "SELECT t.rowid, v.rowid FROM v RIGHT JOIN t ON v.a = t.a");
    try expectRows(&.{}, db, "SELECT 1 FROM t RIGHT JOIN v");
    try expectRows(&.{&.{three}}, db, "SELECT count(*) FROM t FULL JOIN v");
    // A row that is given for one join can match in a later one.
    try expectRows(&.{ &.{ one, two, one }, &.{ .null, one, two }, &.{ .null, three, two }, &.{ .null, .null, three } }, db, "SELECT t.rowid, u.rowid, y.rowid FROM t RIGHT JOIN u ON t.a = u.a AND t.a = 1 RIGHT JOIN t y ON y.a = u.a");
    try expectRows(&.{ &.{ one, two, .null }, &.{ .null, four, one } }, db, "SELECT t.rowid, u.rowid, y.rowid FROM t RIGHT JOIN u USING (a) LEFT JOIN t y ON t.rowid IS NULL AND y.rowid = 1 WHERE u.rowid IN (2, 4)");
    try expectRows(&.{&.{ .{ .integer = 5 }, four, four }}, db, "SELECT count(*), count(u.rowid), count(t.rowid) FROM t FULL JOIN u USING (a) WHERE 1 OR t.a");
    try expectRows(&.{&.{ .null, four }}, db, ids ++ "RIGHT JOIN u USING (a) LIMIT 1 OFFSET 3");
}

test "query: a few small tables cannot use up the memory with a FULL JOIN" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{.{ .sql = "CREATE TABLE t(a)", .node = .{ .rows = &.{ "\x02\x09", "\x02\x08", "\x02\x00" } } }});
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{ .max_held = 64 * 1024 });
    defer db.close();
    const from = " FROM t FULL JOIN t b ON 1 FULL JOIN t c ON 1 FULL JOIN t d ON 1 FULL JOIN t e ON 1 FULL JOIN t f ON 1 FULL JOIN t g ON 1 FULL JOIN t h ON 1";
    try expectRows(&.{&.{.{ .integer = 6561 }}}, db, "SELECT count(*)" ++ from);
    try expectFailure(error.TooBig, db, "SELECT t.a" ++ from ++ " ORDER BY h.a");
}

fn readRightJoined(gpa: Allocator, file: Storage) !void {
    const db: *Database = try .open(gpa, file, .{});
    defer db.close();
    defer testing.expectEqual(.none, WatchedLock.level) catch @panic("a lock is left");
    for ([_]struct { []const u8, []const ?[]const u8 }{
        .{ "SELECT t.s || u.s FROM t RIGHT JOIN u ON t.s || '' < u.s COLLATE nocase WHERE u.s || coalesce(t.s, '') IS NOT 'dc'", &.{ "Ab", "AC", "Ad" } },
        .{ "SELECT s FROM t FULL JOIN u USING (s) FULL JOIN u y USING (s) WHERE coalesce(t.s, 'x') || s <> 'xb' ORDER BY s || 'x'", &.{ "A", "C", "c", "d" } },
    }) |case| {
        var rows = try db.query(case[0]);
        defer rows.deinit();
        for (case[1]) |expected| {
            const value = (try rows.next()).?[0];
            if (expected) |text| try testing.expectEqualStrings(text, value.text.bytes) else try testing.expectEqual(.null, value);
        }
        try testing.expectEqual(null, try rows.next());
    }
}

test "query: failed reads and running out of memory in a RIGHT or FULL JOIN are reported without a leak or a lock" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{
        .{ .sql = "CREATE TABLE t(s)", .node = .{ .rows = &.{ "\x02\x0fA", "\x02\x0fc" } } },
        .{ .sql = "CREATE TABLE u(s)", .node = .{ .rows = &.{ "\x02\x0fb", "\x02\x0fC", "\x02\x0fd" } } },
    });
    defer fixture.deinit();
    try testing.checkAllAllocationFailures(testing.allocator, readRightJoined, .{WatchedLock.wrap(fixture.file)});
    // The header, page 1, and for the first statement the header again, page 2, and page 3.
    for (1..6) |n| {
        var fault: FaultStorage = .init(testing.allocator, .{ .n = n, .options = .{ .op = .read } });
        const file = try fault.wrap(try fixture.mem.open());
        defer file.close();
        try testing.expectError(error.InputOutput, readRightJoined(testing.allocator, WatchedLock.wrap(file)));
    }
}

const failure_sql = "SELECT s || r AS z, *, upper(s) FROM t WHERE 1 < '2' AND a AND z LIKE '%1.0' || ''";

fn readFailing(gpa: Allocator, file: Storage) !void {
    const db: *Database = try .open(gpa, file, .{});
    defer db.close();
    // However it ends, nobody holds the lock after this.
    defer testing.expectEqual(.none, WatchedLock.level) catch @panic("a lock is left");
    var rows = try db.query(failure_sql);
    defer rows.deinit();
    try testing.expectEqual(.shared, WatchedLock.level);
    var count: usize = 0;
    while (try rows.next()) |row| : (count += 1) try testing.expectEqualStrings("X", row[4].text.bytes);
    try testing.expectEqual(2, count);
    try testing.expectEqual(.shared, WatchedLock.level);
}

test "query: failed reads and running out of memory are reported without a leak or a lock" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{.{
        .sql = "CREATE TABLE t(a, r REAL, s TEXT DEFAULT 'x')",
        .node = .{ .rows = &.{ "\x04\x09\x09\x0fx", "\x03\x08\x09", "\x03\x09\x09" } },
    }});
    defer fixture.deinit();
    try testing.checkAllAllocationFailures(testing.allocator, readFailing, .{WatchedLock.wrap(fixture.file)});
    // The header, page 1, the header when the statement starts, and page 2.
    for (1..6) |n| {
        var fault: FaultStorage = .init(testing.allocator, .{ .n = n, .options = .{ .op = .read } });
        const file = try fault.wrap(try fixture.mem.open());
        defer file.close();
        const result = readFailing(testing.allocator, WatchedLock.wrap(file));
        if (n < 5) try testing.expectError(error.InputOutput, result) else try result;
    }
}

test "query: a statement sees the tables and rows of its start, and text in UTF-16 is refused" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{.{ .sql = "CREATE TABLE t(a)", .node = .{ .rows = &.{"\x02\x08"} } }});
    defer fixture.deinit();
    var changed: Fixture = undefined;
    try changed.init(&.{.{ .sql = "CREATE TABLE t(b, c)", .node = .{ .rows = &.{"\x03\x09\x08"} } }});
    defer changed.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    try expectRows(&.{&.{.{ .integer = 0 }}}, db, "SELECT * FROM t");
    // Another table with a higher schema cookie, and then no tables in the two forms of UTF-16.
    for ([_]u8{ 1, 2, 3 }) |encoding| {
        var bytes: [2 * tree_fixture.test_page_size]u8 = undefined;
        try testing.expectEqual(bytes.len, try changed.file.readAt(&bytes, 0));
        bytes[43] = encoding;
        bytes[59] = encoding;
        if (encoding != 1) bytes[header_reader.len + 4] = 0; // The number of tables.
        try fixture.file.writeAt(&bytes, 0);
        if (encoding == 1) {
            try expectRows(&.{&.{ .{ .integer = 1 }, .{ .integer = 0 } }}, db, "SELECT * FROM t");
        } else {
            for ([_][]const u8{ "SELECT * FROM t", "SELECT 1", "SELECT" }) |sql| try testing.expectError(error.Unsupported, db.query(sql));
        }
    }
}
