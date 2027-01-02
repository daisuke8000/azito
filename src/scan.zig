//! Gives the rows for which the `WHERE` of a statement is true, one by one. `query.zig` makes the answer from them.
//!
//! This is the only place that knows where the rows come from: which tables are read, in which direction, and which rowids are
//! looked for. What is done with the rows sees each one only as a list of values. Those that the conditions need are there when
//! the row is given. The others are read when `Scan.read` asks for them, so nothing is read for a row that is left out before.
//!
//! With several tables, a row is made of one row of each. The tables are read in the order of `Plan.tables`, which `join_order.zig` chose: for each row of the first
//! one, all rows of the second one are read, and so on. A condition is computed as soon as all tables that it needs are at a row. If it is
//! not true, the tables after these are not read for that row. So if no row of the first table is left, nothing of the others is read.
//!
//! If a condition compares the rowid of a table with a value of the tables before it, as in `a.k = b.rowid`, that value is computed for each of their
//! rows, and only the row with that rowid is looked for.
//!
//! `index_search.zig` can find the rowids of the rows that can meet the conditions with an index. This is done before the
//! first row of the table is read, and then these rows are read in the order of the table. It is not done if the conditions list the rowids anyway, or if they limit
//! the rowid and have only a range for the index. In a `WITHOUT ROWID` table, the index gives the primary keys of these rows instead. If the conditions are about the
//! primary key itself, the rows are looked for in the table alone, one after the other. If the index has every column that the statement needs, the values are read from its
//! items, in the same order of the rows, and nothing of the table is read.
//!
//! If the index is searched only for constants, this is done once, and the same rows are read for each row of the tables before. If it is searched for a value of those tables, as in
//! `a.k = b.k`, it is done again for each of their rows, and can turn out to be no gain for one of them. Then all rows of the table are read for that one. In both cases, the rows come in the
//! order that they have without an index, so `restartWithout` changes no order. No page of an index stays borrowed while the tables after it are read, except the one of an item that stands
//! for its row.
//!
//! If a condition compares a column with a value of the tables before with `=` or `IS`, and neither the rowid nor an index finds the rows for that, they are kept in memory while the table is read for the
//! first row of those tables. `held_rows.zig` does this. Only once the table was read to its end are the rows taken from there, in the same order. A row that does not have the value is left out before any
//! other condition is computed for it, also if the table is read because there is no room to keep its rows. If the value is refused, the table is read for that row, and every condition is
//! computed as it is written. With a constant too, only the rows that are found for that one are kept.
//!
//! If there is only one table and the statement wants the rows in another order than that of the table, an index can give them in that order. Then its items are read one after the other while the rows are
//! given, and each row is looked for in the table only when something is needed that its item does not have. So nothing after the last row that is asked for is read. But the rows can be
//! anywhere in the table, and then a page is read again and again. So this is done only if the caller needs few rows, or nothing from the table. It ends with `error.OrderNotWorthIt` after
//! too many pages. Each way to read the rows stays the same until `Scan.restartWithout`.
//!
//! A `SELECT` in the `FROM` can be a table too. `subquery.zig` gives its rows then, and there is no rowid and no index to find them with. If it is the first table, its rows pass through one by one. Otherwise all of them
//! are kept there, so that they are the same each time, in the same order.
//!
//! The conditions that belong to a `LEFT JOIN` are computed before the others, and tell which rows of its table match. If there is none for
//! the current row of the tables before it, a row of NULLs is given in their place. The others are computed for that one too.
//!
//! For a `RIGHT JOIN`, it is kept in memory which rows of its table matched, with one bit for each. Once all rows of the tables before it were
//! read, its table is read again, and each row that never matched is given with NULLs in the place of the tables before it. The tables after it
//! are joined with that one as with any other. If there are several such joins, this is done for one after the other, in the order in which they
//! are written, because those rows can match in a later one. A `FULL JOIN` is both a `LEFT` and a `RIGHT JOIN`.
//!
//! The `WHERE` leaves out rows of all joins together, so no part of it is computed before the last `RIGHT JOIN` has its row.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Column = @import("create_table.zig").Column;
const Collected = @import("conditions.zig").Conditions;
const Cursor = @import("database.zig").Cursor;
const Definition = @import("create_table.zig").Definition;
const Entry = @import("schema.zig").Entry;
const evaluate = @import("evaluate.zig");
const HeldRows = @import("held_rows.zig").HeldRows;
const index_search = @import("index_search.zig");
const HeldPlan = @import("held_rows.zig").Plan;
const Index = @import("table_index.zig").Index;
const IndexCursor = @import("index_cursor.zig").IndexCursor;
const Expression = @import("evaluate.zig").Expression;
const missingValue = @import("default_value.zig").missingValue;
const Outer = @import("conditions.zig").Outer;
const record = @import("record.zig");
const resolve = @import("resolve.zig");
const rowid_range = @import("rowid_range.zig");
const subquery = @import("subquery.zig");

/// The maximum amount of memory kept for the next row, so that the memory of a large row is not
/// held after it has been read.
pub const retained_size = 64 * 1024;

/// How much each row of the table, and each value that is read from it, adds to what the statement can hold. This is enough to
/// keep the values of every row as they are, with what a group or an arena needs around them. So the limit is not about how large the table is, but
/// about what the statement makes of it.
const allowance_per_row = 1024;
const allowance_per_value = 128;
const allowed_copies = 8;

/// The conditions that a row has to meet.
pub const Conditions = struct {
    /// Those to which no column matters. They are computed only once, before the first row.
    constant: []const Expression,
    /// The others, by the last table that each of them needs. One for each of `Plan.tables`.
    by_table: []OfTable,
    /// What the conditions say about the columns that have an index, for each of `Plan.tables`. `Plan.init` chooses one index for each.
    finders: []index_search.Finder,
    /// null if there is no `RIGHT` or `FULL JOIN`.
    last_right: ?LastRight,

    /// What sqlite3 computes of the `WHERE` when it looks for the rows that never matched in the last `RIGHT` or `FULL JOIN`. It does so before it
    /// knows whether a row did, so these can be refused for one that did. They are in `OfTable.by_row` of its table too.
    pub const LastRight = struct {
        /// The index of its table.
        table: usize,
        /// Those that need only the tables before it, whose values are all NULL. They are computed once, before the first row.
        of_nulls: []const Expression,
        /// Those that need its table.
        by_row: []const Expression,
    };

    /// The conditions that can be computed once a table and all tables before it are at a row.
    pub const OfTable = struct {
        /// For the table of a `LEFT`, `RIGHT`, or `FULL JOIN`, the conditions that tell which rows match. null for other tables.
        matching: ?Matching,
        by_row: []const Expression,
        /// What the conditions in `matching`, or else `by_row`, say about the rowid of this table. Empty if they do not limit it. What `by_row`
        /// say does not count beside `matching`, because a row that they leave out can still be one that matches. With a `RIGHT` or `FULL JOIN`
        /// anywhere, all rows of every table are read, so this is empty.
        searches: []rowid_range.Search,
        /// The one of these conditions that finds the only row that there can be for a row of the tables before. Then `searches` is empty.
        lookup: ?rowid_range.Lookup,
        /// Those that are computed for each row of the tables before, with the one rowid that `searches` let through, before the table is read.
        checks: []const rowid_range.Lookup,
        /// The index that tells which rows are worth reading, besides what `searches` say. null if there is none, or before
        /// `Plan.init`.
        index: ?index_search.Search,
        /// The index that gives the rows in the order that the statement wants. null if there is none, or before `Plan.init`. If it cannot be used when the statement
        /// runs, `index` still can.
        ordered: ?index_search.Ordered,
        /// Those of the conditions that compare a column with a value of the tables before, for a table whose rows can be kept in memory. Empty for any other table.
        equalities: []const index_search.Equality,
        /// How the rows are found by `equalities`. null if there are none, if the rowid or `index` finds the rows for each row of the tables before, or before `Plan.init`.
        held: ?HeldPlan,
        /// What `by_row` need from this table besides what is in `matching`. What they need from the tables before it is in the needs of
        /// those.
        needs: Needs,
        /// What else is needed from this table once `by_row` are true: the values for the conditions of later tables, and those for
        /// other parts of the statement that `constant` named first.
        later_needs: Needs,

        /// The conditions that belong to a `LEFT`, `RIGHT`, or `FULL JOIN`.
        pub const Matching = struct {
            by_row: []const Expression,
            /// Which rows there are besides those that match.
            join: Outer,
            /// What `by_row` need from this table.
            needs: Needs,
        };

        /// Those that `searches` are made from.
        fn searched(self: *const OfTable) []const Expression {
            return if (self.matching) |*matching| matching.by_row else self.by_row;
        }

        /// Whether `searches` and `index` find the same rows for each row of the tables before.
        fn findsSameRows(self: *const OfTable) bool {
            return self.lookup == null and self.checks.len == 0 and if (self.index) |*search| !search.needs_row else true;
        }
    };

    /// `rows` has prepared nothing before. Adds the values that the conditions need to it. `indexes` has those that can be used of each table, as for `index_search.Finder`. `can_hold` tells of each
    /// table whether its rows can be kept in memory. Without a `RIGHT` or `FULL JOIN`, both can be of any table, and otherwise of none.
    pub fn init(arena: Allocator, rows: *evaluate.Preparer, conditions: *const Collected, indexes: []const []const Index, can_hold: []const bool) evaluate.PrepareError!Conditions {
        const finders = try arena.alloc(index_search.Finder, rows.definitions.len);
        for (finders, indexes, can_hold, 0..) |*finder, of_table, is_holdable, table| {
            std.debug.assert((of_table.len == 0 and !is_holdable) or conditions.last_right == null);
            finder.* = try .init(arena, rows.definitions, table, rows.variables, of_table);
        }
        const Found = struct { matching: std.ArrayList(Expression) = .empty, by_row: std.ArrayList(Expression) = .empty, searches: std.ArrayList(rowid_range.Search) = .empty, lookups: std.ArrayList(rowid_range.Lookup) = .empty, equalities: std.ArrayList(index_search.Equality) = .empty };
        const found = try arena.alloc(Found, rows.definitions.len);
        @memset(found, .{});
        var constant: std.ArrayList(Expression) = .empty;
        var of_nulls: std.ArrayList(Expression) = .empty;
        var of_last_right: std.ArrayList(Expression) = .empty;
        // For each place, the first step that needs the value. It is never one before the table that the value is from.
        var first_steps: std.ArrayList(Step) = .empty;
        var uses: std.ArrayList(usize) = .empty;
        rows.uses = &uses;
        defer rows.uses = null;
        for (conditions.list.items) |condition| {
            uses.clearRetainingCapacity();
            const is_outer = if (condition.on) |on| on.is_outer else false;
            const prepared: evaluate.Preparer.Condition = if (is_outer)
                .{ .expression = try rows.prepareOuterJoinCondition(condition.expression), .is_constant = false }
            else
                try rows.prepareCondition(condition.expression);
            const sources = rows.columns.items;
            try first_steps.appendNTimes(arena, .never, sources.len - first_steps.items.len);
            // What belongs to a join is computed only if there is a row before it. Without a `RIGHT JOIN`, an ordinary one has nothing of its own.
            if (prepared.is_constant and condition.on == null) {
                try constant.append(arena, prepared.expression);
                continue;
            }
            var last_used: usize = 0;
            for (uses.items) |place| last_used = @max(last_used, sources[place].table().?);
            // A condition of an outer join needs no later table, and neither does one of any join if there is a `RIGHT JOIN` after it. That was
            // refused before. What is not before the last `RIGHT JOIN` decides only about the rows that this one gives.
            const first_table = first_table: {
                const last_right = conditions.last_right orelse 0;
                const on = condition.on orelse break :first_table last_right;
                break :first_table if (on.is_outer or on.table < last_right) on.table else last_right;
            };
            const table = @max(first_table, last_used);
            const step: Step = .{ .table = table, .is_matching = is_outer };
            for (uses.items) |place| if (step.isBefore(first_steps.items[place])) {
                first_steps.items[place] = step;
            };
            const of_table = &found[table];
            const list = if (is_outer) &of_table.matching else &of_table.by_row;
            if (conditions.last_right == null and is_outer == conditions.joins[table].is_left) {
                try rowid_range.addSearches(arena, rows.definitions, rows.variables, table, &of_table.searches, condition.expression, &prepared.expression, is_outer, list.items.len);
                if (rowid_range.Lookup.of(table, condition.expression, &prepared.expression, sources, uses.items, list.items.len)) |lookup| try of_table.lookups.append(arena, lookup);
                // As for the rowid, the `WHERE` says nothing about which rows of a `LEFT JOIN` match.
                try finders[table].add(condition.expression, &prepared.expression, sources, uses.items);
                if (can_hold[table]) if (index_search.Equality.ofCondition(table, condition.expression, &prepared.expression, sources, uses.items)) |equality| {
                    if (equality.needs_row) try of_table.equalities.append(arena, equality);
                };
            }
            try list.append(arena, prepared.expression);
            if (condition.on == null and table == conditions.last_right) {
                try (if (last_used < table) &of_nulls else &of_last_right).append(arena, prepared.expression);
            }
        }

        const by_table = try arena.alloc(OfTable, found.len);
        for (by_table, found, conditions.joins, 0..) |*of_table, one, join, table| {
            var matching_places: std.ArrayList(usize) = .empty;
            var places: std.ArrayList(usize) = .empty;
            var later_places: std.ArrayList(usize) = .empty;
            for (rows.columns.items, first_steps.items, 0..) |source, first_step, place| {
                if (source.table() != table) continue;
                const list = if (first_step.table != table) &later_places else if (first_step.is_matching) &matching_places else &places;
                try list.append(arena, place);
            }
            const way: rowid_range.Way = .of(one.searches.items, one.lookups.items);
            of_table.* = .{
                .matching = if (join.is_left or join.is_right) .{
                    .by_row = one.matching.items,
                    .join = join,
                    .needs = try .ofPlaces(arena, rows.definitions, rows.columns.items, matching_places.items, .matching),
                } else null,
                .by_row = one.by_row.items,
                .searches = if (way == .lookup) &.{} else one.searches.items,
                .lookup = if (way == .lookup) way.lookup else null,
                .checks = if (way == .known) one.lookups.items else &.{},
                .index = null,
                .ordered = null,
                .equalities = one.equalities.items,
                .held = null,
                .needs = try .ofPlaces(arena, rows.definitions, rows.columns.items, places.items, .conditions),
                .later_needs = try .ofPlaces(arena, rows.definitions, rows.columns.items, later_places.items, .later_conditions),
            };
        }
        const last_right: ?LastRight = if (conditions.last_right) |table| .{ .table = table, .of_nulls = of_nulls.items, .by_row = of_last_right.items } else null;
        return .{ .constant = constant.items, .by_table = by_table, .finders = finders, .last_right = last_right };
    }

    /// `needed` is as for `index_search.Finder.choose`.
    fn chooseIndex(finder: *const index_search.Finder, of_table: *const OfTable, needed: []const usize) Allocator.Error!?index_search.Search {
        if (of_table.lookup != null or rowid_range.areListed(of_table.searches)) return null;
        const search = try finder.choose(needed) orelse return null;
        // A range of rowids needs no other tree than that of the table, so it comes before a range in an index.
        return if (search.keys.len == 0 and of_table.searches.len > 0) null else search;
    }

    /// When a condition is computed: once all tables up to this one are at a row, and first those that tell whether the row matches.
    const Step = struct {
        table: usize,
        is_matching: bool,

        const never: Step = .{ .table = std.math.maxInt(usize), .is_matching = false };

        fn isBefore(self: Step, other: Step) bool {
            return if (self.table == other.table) self.is_matching and !other.is_matching else self.table < other.table;
        }
    };
};

/// Which rows to give, and how to find them. It does not change while a `Scan` uses it.
pub const Plan = struct {
    /// In the order of `Query.tables`. Empty if there is no `FROM`.
    tables: []const Table,
    conditions: Conditions,
    /// How many values all expressions of the statement need from a row.
    value_count: usize,

    /// One of the tables that the rows are made of.
    pub const Table = struct {
        entry: *const Entry,
        /// What gives the rows, if it is a `SELECT` in the `FROM`.
        subquery: ?*const subquery.Subquery = null,
        /// Whether the table is read from its last row to its first.
        is_backward: bool,
    };

    /// Sets when the values in the searches of `conditions` are computed, which depends on the direction. Also chooses the index of each table, which depends on what the
    /// whole statement needs: `sources` has the sources of all values, in any number of parts. `order` is the one that the rows are wanted in, if that is another one than that of the
    /// table. There can be one only if there is one table. `Scan.isOrdered` tells whether they come so.
    pub fn init(arena: Allocator, tables: []const Table, conditions: Conditions, sources: []const []const evaluate.Source, value_count: usize, order: ?index_search.Order) Allocator.Error!Plan {
        std.debug.assert(order == null or tables.len == 1);
        for (conditions.finders, conditions.by_table) |*finder, *of_table| {
            var needed: std.ArrayList(usize) = .empty;
            for (sources) |part| for (part) |source| switch (source) {
                .column => |column| if (column.table == finder.table) try needed.append(arena, column.index),
                .rowid, .aggregate, .key => {},
            };
            of_table.index = try Conditions.chooseIndex(finder, of_table, needed.items);
            const used = if (of_table.index) |*search| search else null;
            if (of_table.findsSameRows() and of_table.equalities.len > 0) {
                const cover = if (used) |search| (if (search.cover) |*cover| cover else null) else null;
                of_table.held = try .init(arena, of_table.equalities, finder.definition, needed.items, cover);
            }
            // If only the rowid tells which rows are read, they come in the order of the table.
            if (order) |wanted| if (used != null or of_table.searches.len == 0) {
                of_table.ordered = try finder.chooseOrdered(wanted, needed.items, used);
            };
        }
        for (tables, conditions.by_table) |*table, *of_table| {
            const setTimings = if (of_table.matching == null) &rowid_range.setTimings else &rowid_range.setLeftJoinTimings;
            setTimings(of_table.searches, table.is_backward);
        }
        return .{ .tables = tables, .conditions = conditions, .value_count = value_count };
    }
};

/// The errors of finding a row and computing its conditions.
pub const Error = Cursor.Error || evaluate.Error || error{
    /// The value of a `LIMIT` or `OFFSET` is not an integer, and not a real number or text that equals
    /// one. sqlite3 refuses it even if there are no rows. This module finds only those in the `FROM`.
    DatatypeMismatch,
};

/// The errors of `Scan.next`.
pub const NextError = Error || error{
    /// The rows come in the order of an index, and so many pages were read for them that it is better to read them in the order of the table. Only if `Scan.isOrdered`.
    OrderNotWorthIt,
};

/// What gives the rows of one table.
///
/// This is no union, because a debug build puts copies of a union on the stack, and a `Cursor` is large. `SELECT`s can be hundreds deep in each other.
pub const Origin = struct {
    /// A `SELECT` in the `FROM`. null for a table.
    subquery: ?*subquery.Run = null,
    /// Only for a table.
    cursor: Cursor = undefined,

    fn deinit(self: *Origin) void {
        if (self.subquery) |run| run.deinit() else self.cursor.deinit();
    }
};

/// What changes if everything is read without an index and in the written order.
pub const Plainer = enum {
    nothing,
    /// The rows are found in another way, but come in the same order.
    way,
    /// Their order changes too.
    order,

    /// The one of the two that changes more.
    pub fn max(a: Plainer, b: Plainer) Plainer {
        return if (@backingInt(a) > @backingInt(b)) a else b;
    }
};

/// Gives the rows of a `Plan`. Call `addOrigin` for each table, `start` once, and then `next` for each row. After an error, only
/// `restartWithout` and `deinit` can be called.
pub const Scan = struct {
    plan: *const Plan,
    /// One for each of `Plan.tables`, once all were added.
    origins: std.ArrayList(Origin),
    /// One for each of `origins`. They are there from `start` on.
    levels: []Level = &.{},
    /// Whether something of a row is still needed after the next one was read. Then what is read adds to what the statement can hold.
    keeps_rows: bool,
    /// Owns `levels` and what they point to. Its own allocator has `origins`, which stay when that is freed.
    arena: std.heap.ArenaAllocator,
    /// Whether the first row was asked for.
    is_started: bool = false,
    /// Whether the conditions without a column leave out every row.
    has_no_rows: bool = false,
    /// The first table whose rows are read now. This is 0 until all rows of the first table were read. Then it is the one of each `RIGHT JOIN` in
    /// turn, whose rows that never matched are given, and the tables before it are at a row of NULLs.
    first_table: usize = 0,
    /// Whether an index or `Level.held` decided which rows of any table were read at any time since `start`, or is being read or filled to find that out. This stays so if that is no gain for a later row of
    /// the tables before, because the rows that were left out until then still did not add to what the statement can hold.
    uses_index: bool = false,
    /// Whether `Conditions.OfTable.ordered` is used. Then `uses_index` is false.
    uses_order: bool = false,
    /// What may not be used any more.
    avoided: Avoided = .nothing,

    /// What `restartWithout` leaves out.
    pub const Avoided = enum {
        nothing,
        /// An index that is used for the order of the rows.
        order,
        /// Every index, and `Level.held`.
        indexes,
    };

    /// What is known of one table. It is read once for each row of the tables before it.
    const Level = struct {
        /// Whether `ranges`, `conditions`, and `first_row_error` are there, and `found` if that does not depend on the tables before.
        is_prepared: bool = false,
        /// Where the rows are, if the conditions limit the rowid, whatever the row of the tables before is.
        ranges: ?[]const rowid_range.Range = null,
        /// Whether a condition without a value of the row is false. Then `Conditions.OfTable.checks` are not computed.
        is_left_out: bool = false,
        /// The rowid that `Conditions.OfTable.lookup` found.
        looked_up: rowid_range.Range = undefined,
        /// What an index said about the rows. If it is searched for a value of the tables before, this is for their current row.
        found: Found = .anything,
        /// Owns the values that the index is searched for, as long as `found` needs them.
        found_memory: evaluate.Memory,
        /// Those of the conditions that the searches are made from that are not known to be true for all rows that are read.
        conditions: []const Expression = &.{},
        /// The reason to refuse the statement if there is a row in `ranges`.
        first_row_error: ?evaluate.Error = null,
        /// The way through `ranges` or `Found.rowids`. null if all rows are read. It starts again each time the table is read.
        walk: ?Walk = null,
        /// The way through `Found.items`. It starts again each time the table is read.
        item_walk: ?ItemWalk = null,
        /// The rows of the table, if `Conditions.OfTable.held` is used.
        held: ?HeldRows = null,
        /// What `Conditions.OfTable.held` says about the rows for the current row of the tables before.
        wanted: HeldPlan.Wanted = .anything,
        /// Owns `wanted`.
        wanted_memory: evaluate.Memory,
        /// The way through those of `held` that are wanted. null if the table is read. It starts again each time.
        held_walk: ?HeldRows.Walk = null,
        /// Whether the table is at a row, or `is_null_row`.
        is_at_row: bool = false,
        /// Whether the current row is the one of NULLs, because no row of the table matches, or because a row of a later table never matched. Then
        /// the cursor is at no row.
        is_null_row: bool = false,
        /// Whether a row matched since the table was started. Only for a table with `Conditions.OfTable.matching`.
        has_match: bool = false,
        /// The rows that matched at any time, by their numbers. Only for the table of a `RIGHT JOIN`. Those at the end that did not can be missing.
        matched: std.DynamicBitSetUnmanaged = .{},
        /// Which of the rows that are read the current one is, counting from 0. The file does not change while it is read, so each row has the same
        /// number every time, also if it comes from `held`, unless `Scan.readsOtherRows`.
        row_number: usize = 0,
        /// For each row, by its number, what it added to what the statement can hold already. It does so only once for each purpose, whenever
        /// that is. If it did so for each row of the other tables, a few small tables would be enough to use up the memory. The first table is
        /// read only once, so there this has only the current row. Rows at the end that added nothing yet can be missing.
        counted: std.ArrayList(Counted) = .empty,
        /// The same by `Scan.rowKey`, for a table of which other rows are read each time.
        counted_keys: std.AutoHashMapUnmanaged(i64, Counted) = .empty,
        /// Owns what was read from the current row while the tables after it are read. The last table does not need it for that.
        memory: evaluate.Memory,
        /// Those of this table and of the ones before it that the conditions need.
        values: []const record.Value = &.{},

        fn keepMatch(self: *Level) Allocator.Error!void {
            const len = self.matched.bit_length;
            if (self.row_number >= len) try self.matched.resize(self.memory.budget.gpa, @max(2 * len, self.row_number + 1), false);
            self.matched.set(self.row_number);
        }

        fn hasMatched(self: *const Level) bool {
            return self.row_number < self.matched.bit_length and self.matched.isSet(self.row_number);
        }
    };

    /// What an index said about the rows of a table.
    const Found = union(enum) {
        /// Nothing, so only `Level.ranges` counts.
        anything,
        /// The rowids of the rows that are worth reading. Each of them has to be one of a row.
        rowids: []const rowid_range.Range,
        /// Items that are read in the place of the rows, because they have all that is needed, in the order of the table. Then the cursor of the table is at no row.
        items: []const index_search.FoundItem,
        /// Places in a `WITHOUT ROWID` table, because the conditions are about its primary key.
        rows: index_search.Items,
        /// The primary keys of the rows of a `WITHOUT ROWID` table.
        keys: index_search.FoundKeys,
        /// Items in the order of which the rows are given. Then there is only one table.
        ordered: OrderedWalk,

        fn deinit(self: *Found, gpa: Allocator) void {
            switch (self.*) {
                .anything, .rows => {},
                .rowids => |ranges| gpa.free(ranges),
                .items => |items| gpa.free(items),
                .keys => |*keys| keys.deinit(),
                .ordered => |*walk| walk.cursor.deinit(),
            }
            self.* = .anything;
        }
    };

    /// What a row was needed for. This takes two bytes for each row of a table.
    const Counted = std.EnumSet(Needs.Purpose);

    /// Reads and computes nothing.
    pub fn init(gpa: Allocator, plan: *const Plan, keeps_rows: bool) Allocator.Error!Scan {
        const origins: std.ArrayList(Origin) = try .initCapacity(gpa, plan.tables.len);
        return .{ .plan = plan, .origins = origins, .keeps_rows = keeps_rows, .arena = .init(gpa) };
    }

    /// Takes `origin`, which has not been moved yet and is the one of the next of `Plan.tables`.
    pub fn addOrigin(self: *Scan, origin: Origin) void {
        self.origins.appendAssumeCapacity(origin);
    }

    /// The cursor of the table with this index, which is one of the file.
    fn cursorOf(self: *const Scan, table: usize) *Cursor {
        return &self.origins.items[table].cursor;
    }

    /// What `restartWithout` changes for the `SELECT`s in the `FROM` if no index is used any more.
    pub fn plainerInside(self: *const Scan) Plainer {
        var most: Plainer = .nothing;
        for (self.origins.items) |*origin| if (origin.subquery) |run| {
            most = .max(most, run.rows.plainer());
        };
        return most;
    }

    /// Frees the memory and the cursors.
    pub fn deinit(self: *Scan) void {
        // These can have pages too, and the last cursor releases the lock.
        self.freeLevels();
        for (self.origins.items) |*origin| origin.deinit();
        self.origins.deinit(self.arena.child_allocator);
        self.arena.deinit();
        self.* = undefined;
    }

    /// Forgets everything but the plan and the cursors, so that `start` can be called again. From then on, `avoided` is not used. This can be called after an
    /// error too. The `SELECT`s in the `FROM` start again as well, and use no index either if that is avoided.
    pub fn restartWithout(self: *Scan, avoided: Avoided) void {
        // The pages of the tables can be in the way of the trees that are read first now.
        self.finishWith(avoided);
        self.freeLevels();
        self.is_started = false;
        self.has_no_rows = false;
        self.first_table = 0;
        self.uses_index = false;
        self.uses_order = false;
        self.avoided = avoided;
    }

    /// Continues with another plan for the same tables. The one with the index `i` in the old plan has the index `places[i]` in the new one. Call it only between `restartWithout` and `start`. `keeps_rows` is as for `init`.
    pub fn changePlan(self: *Scan, plan: *const Plan, places: []const usize, keeps_rows: bool) void {
        var wanted: [resolve.max_tables]usize = undefined;
        const left = wanted[0..places.len];
        @memcpy(left, places);
        for (left, 0..) |*place, i| while (place.* != i) {
            const to = place.*;
            std.mem.swap(Origin, &self.origins.items[i], &self.origins.items[to]);
            std.mem.swap(usize, place, &left[to]);
        };
        self.plan = plan;
        self.keeps_rows = keeps_rows;
    }

    /// Whether the rows come in the order that `Plan.init` was asked for. Known from `start` on.
    pub fn isOrdered(self: *const Scan) bool {
        return self.uses_order;
    }

    /// Returns the borrowed pages once no more rows are needed. After this, only `restartWithout` and `deinit` can be called.
    pub fn finish(self: *Scan) void {
        self.finishWith(.nothing);
    }

    /// `avoided` is for the `SELECT`s in the `FROM`. Each of them starts again only once here, because that goes on for those inside of it.
    fn finishWith(self: *Scan, avoided: Avoided) void {
        self.returnPages();
        for (self.origins.items) |*origin| if (origin.subquery) |run| run.restart(avoided);
    }

    fn returnPages(self: *Scan) void {
        for (self.levels) |*level| {
            if (level.found == .ordered) level.found.ordered.cursor.path.reset(.none);
            if (level.item_walk) |*walk| walk.cursor.path.reset(.none);
            if (level.held) |*held| held.clear();
        }
        for (self.origins.items) |*origin| if (origin.subquery == null) switch (origin.cursor.tree) {
            inline else => |*tree| tree.path.reset(.none),
        };
    }

    fn freeLevels(self: *Scan) void {
        for (self.levels) |*level| {
            level.counted.deinit(level.memory.budget.gpa);
            level.counted_keys.deinit(level.memory.budget.gpa);
            level.matched.deinit(level.memory.budget.gpa);
            if (level.item_walk) |*walk| walk.cursor.deinit();
            level.found.deinit(level.memory.budget.gpa);
            level.found_memory.deinit();
            if (level.held) |*held| held.clear();
            level.wanted_memory.deinit();
            level.memory.deinit();
        }
        self.levels = &.{};
        // With many tables, these take so much that the next ones may not fit beside them.
        _ = self.arena.reset(.free_all);
    }

    /// Computes what does not depend on a row. No row is read. `wanted` is how many rows are needed if they come in the order that `Plan.init` was asked for, or null if that is all of
    /// them.
    pub fn start(self: *Scan, memory: *evaluate.Memory, wanted: ?u64) Error!void {
        self.levels = try self.arena.allocator().alloc(Level, self.origins.items.len);
        for (self.levels) |*level| level.* = .{ .memory = .init(memory.budget), .found_memory = .init(memory.budget), .wanted_memory = .init(memory.budget) };
        self.has_no_rows = !try areTrue(memory, self.plan.conditions.constant, &.{});
        // The values for the other tables are computed only if there is a row before them.
        if (!self.has_no_rows and self.levels.len > 0) try self.prepare(0, wanted);
    }

    /// Moves to the next row for which the conditions are true. Returns room for all of its values, with those that the
    /// conditions need. `memory` owns them, and forgets the previous row.
    pub fn next(self: *Scan, memory: *evaluate.Memory) NextError!?[]record.Value {
        const is_first = !self.is_started;
        self.is_started = true;
        if (self.has_no_rows) return null;
        const values = if (self.levels.len > 0)
            try self.nextJoined(memory, is_first) orelse return null
        else if (is_first)
            // Without a table, there is one row that has no values.
            try self.startRow(memory)
        else
            return null;
        if (self.keeps_rows) {
            if (self.levels.len == 0) memory.budget.allow(allowance_per_row);
            for (self.levels, 0..) |*level, table| {
                // Nothing was read for a row of NULLs.
                // What is read for the rows of a `SELECT` was counted there.
                if (!level.is_null_row and self.origins.items[table].subquery == null and try self.countOnce(table, .row)) memory.budget.allow(allowance_per_row);
            }
        }
        return values;
    }

    /// Reads the values in `needs` from the current row to their places in `values`. They are valid until `memory` is reset
    /// or the next call of `next`. Without a table, this does nothing.
    ///
    /// Every value that is read from a table comes through here, so that it adds to what the statement can hold before anything
    /// copies it.
    pub fn read(self: *Scan, memory: *evaluate.Memory, needs: *const Needs, values: []record.Value) Error!void {
        for (needs.by_table) |*of_table| {
            if (self.levels[of_table.table].is_null_row) {
                of_table.setNulls(values);
                continue;
            }
            if (self.origins.items[of_table.table].subquery) |run| {
                for (of_table.stored) |*stored| values[stored.place] = Cursor.convertStored(try run.value(stored.position), stored.column.*);
                continue;
            }
            try self.readTable(memory, needs.purpose, of_table, values);
        }
    }

    /// The part of `read` for a table of the file.
    fn readTable(self: *Scan, memory: *evaluate.Memory, purpose: Needs.Purpose, of_table: *const TableNeeds, values: []record.Value) Cursor.Error!void {
        const arena = memory.uncounted();
        const level = &self.levels[of_table.table];
        const cursor = self.cursorOf(of_table.table);
        const held_values = if (level.held_walk) |*walk| walk.row.values else null;
        if (held_values) |held| of_table.takeHeld(level.held.?.plan, held, level.held_walk.?.row.place.rowid, values) else switch (level.found) {
            .items => {
                const walk = &level.item_walk.?;
                try of_table.readItem(arena, &walk.cursor, walk.cover, walk.rowid, values);
            },
            .ordered => |*walk| {
                const cover = &walk.ordered.cover;
                if (of_table.isIn(cover)) {
                    try of_table.readItem(arena, &walk.cursor, cover, walk.rowid, values);
                } else {
                    try walk.findRow(arena, cursor);
                    try of_table.read(arena, cursor, values);
                }
            },
            .anything, .rowids, .rows, .keys => try of_table.read(arena, cursor, values),
        }
        if (!self.keeps_rows or !try self.countOnce(of_table.table, purpose)) return;
        for (of_table.stored) |stored| memory.budget.allow(allowance_per_value +| switch (values[stored.place]) {
            .text, .blob => |content| allowed_copies *| content.len,
            .null, .integer, .real => 0,
        });
    }

    /// Whether the current row of the table with this index did not add to what the statement can hold for this purpose yet. From now on, it did.
    fn countOnce(self: *Scan, table: usize, purpose: Needs.Purpose) Allocator.Error!bool {
        if (purpose == .one_column) return true;
        const level = &self.levels[table];
        const gpa = level.memory.budget.gpa;
        const purposes = if (self.readsOtherRows(table)) purposes: {
            const entry = try level.counted_keys.getOrPutValue(gpa, self.rowKey(table) orelse return false, .empty);
            break :purposes entry.value_ptr;
        } else purposes: {
            const index = if (table == 0) 0 else level.row_number;
            const counted = &level.counted;
            if (index >= counted.items.len) try counted.appendNTimes(gpa, .empty, index + 1 - counted.items.len);
            break :purposes &counted.items[index];
        };
        if (purposes.contains(purpose)) return false;
        purposes.insert(purpose);
        return true;
    }

    /// Whether the rows that are read of this table depend on the row of the tables before.
    fn readsOtherRows(self: *const Scan, table: usize) bool {
        const conditions = &self.plan.conditions.by_table[table];
        if (conditions.lookup != null) return true;
        return self.avoided != .indexes and if (conditions.index) |*search| search.needs_row else false;
    }

    /// A number that the current row has every time, and no other row of the table with this index. Returns null if it is not known. That is so only if an index was used or tried, so
    /// if the row is missed in what the statement can hold, the statement runs again without it.
    fn rowKey(self: *const Scan, table: usize) ?i64 {
        const level = &self.levels[table];
        const cursor = self.cursorOf(table);
        const has_rowids = cursor.tree == .rows;
        const place = if (level.found == .items) place: {
            const walk = &level.item_walk.?;
            if (has_rowids) return walk.rowid;
            break :place walk.cursor.itemPlace();
        } else place: {
            if (has_rowids) return cursor.rowid().?;
            // Where the items stand for the rows, only they are counted, because each of them is at another place than its row.
            if (self.plan.conditions.by_table[table].index.?.cover != null) return null;
            break :place cursor.tree.keys.itemPlace();
        };
        return @bitCast(@as(u64, place.page) << 32 | place.cell);
    }

    /// Finds out which rows of the table with this index are worth reading, if the conditions limit them, as far as that does not depend on the tables before.
    fn prepare(self: *Scan, table: usize, wanted: ?u64) Error!void {
        try self.limitRowids(table);
        if (self.plan.conditions.by_table[table].ordered) |*ordered| {
            // Also while it is being found out.
            self.uses_order = true;
            self.uses_order = try self.followIndex(table, ordered, wanted);
            if (self.uses_order) return;
        }
        if (self.plan.conditions.by_table[table].index) |*search| if (!search.needs_row) try self.findWithIndex(table, search);
    }

    /// Reads the rows in the order of an index. Returns false if that should not be done, and then nothing has changed.
    fn followIndex(self: *Scan, table: usize, ordered: *const index_search.Ordered, wanted: ?u64) Error!bool {
        const level = &self.levels[table];
        if (self.avoided != .nothing or level.first_row_error != null) return false;
        if (level.ranges) |ranges| if (ranges.len == 0) return false;
        const path = switch (self.cursorOf(table).tree) {
            inline else => |*tree| &tree.path,
        };
        // Each of the rows can be on a page of its own, and finding it takes some more.
        const needs_few = if (wanted) |count| count <= OrderedWalk.free_pages / 2 else false;
        var page_limit: ?u64 = null;
        if (!needs_few and !ordered.has_all) {
            const count = wanted orelse return false;
            page_limit = try OrderedWalk.pageLimit(self.cursorOf(table));
            if (count > page_limit.? / 2) return false;
        }
        // The values are needed until the last row, so they stay in `level.found_memory`.
        const items = try ordered.search.start(&level.found_memory, path.pager, &.{}, ordered.is_backward) orelse {
            level.found_memory.reset(.free_all);
            return false;
        };
        if (ordered.search.target == .row) {
            level.found = .{ .rows = items };
            return true;
        }
        level.found = .{ .ordered = .{
            .items = items,
            .ordered = ordered,
            .cursor = .init(path.pager, path.usable_size, ordered.search.root_page),
            .ranges = level.ranges orelse rowid_range.everything,
            .cost = if (!ordered.has_all) .{ .pages = path.pager.read_count } else if (needs_few) .nothing else .{ .overflow = 0 },
            .page_limit = page_limit,
        } };
        return true;
    }

    /// Sets `Level.found` to what `search` finds for the current row of the tables before, or to `anything` if the index should not be used. The table with this index has to be at no row.
    fn findWithIndex(self: *Scan, table: usize, search: *const index_search.Search) Error!void {
        const level = &self.levels[table];
        const memory = &level.found_memory;
        level.found.deinit(memory.budget.gpa);
        memory.reset(.{ .retain_with_limit = retained_size });
        // If a value was refused, that counts as soon as there is a row, whether the other conditions are true for it or not.
        if (self.avoided == .indexes or level.first_row_error != null) return;
        if (level.ranges) |ranges| if (ranges.len == 0) return;
        const used_index = self.uses_index;
        self.uses_index = true;
        if (try self.searchIndex(table, search)) |found| {
            level.found = found;
        } else if (!search.needs_row) {
            self.uses_index = used_index;
        }
        if (level.found == .rows) return;
        memory.reset(if (search.needs_row) .{ .retain_with_limit = retained_size } else .free_all);
    }

    /// The part of `findWithIndex` that reads the index. Returns null if it should not be used.
    fn searchIndex(self: *Scan, table: usize, search: *const index_search.Search) Error!?Found {
        const level = &self.levels[table];
        const path = switch (self.cursorOf(table).tree) {
            inline else => |*tree| &tree.path,
        };
        // After the last row of a range, it can still have the pages of that one. The index can need the room in the cache.
        path.reset(.none);
        const memory = &level.found_memory;
        const gpa = memory.budget.gpa;
        const row: []const record.Value = if (table > 0) self.levels[table - 1].values else &.{};
        if (search.cover != null) {
            const items = try search.findItems(gpa, memory, path.pager, path.usable_size, row) orelse return null;
            const limits = level.ranges orelse return .{ .items = items };
            defer gpa.free(items);
            return .{ .items = try itemsWithin(gpa, items, limits) };
        }
        switch (search.target) {
            .rowid => {
                const rowids = try search.find(gpa, memory, path.pager, path.usable_size, row) orelse return null;
                const limits = level.ranges orelse return .{ .rowids = rowids };
                defer gpa.free(rowids);
                return .{ .rowids = try rowid_range.intersect(gpa, rowids, limits) };
            },
            .row => return .{ .rows = try search.start(memory, path.pager, row, false) orelse return null },
            .primary_key => return .{ .keys = try search.findKeys(gpa, memory, path.pager, path.usable_size, row) orelse return null },
        }
    }

    /// Copies those of `items` whose rowids are in `ranges`. Both are in ascending order. The caller frees the result.
    fn itemsWithin(gpa: Allocator, items: []const index_search.FoundItem, ranges: []const rowid_range.Range) Allocator.Error![]const index_search.FoundItem {
        var within: std.ArrayList(index_search.FoundItem) = .empty;
        defer within.deinit(gpa);
        var rest = ranges;
        for (items) |item| {
            while (rest.len > 0 and rest[0].last < item.rowid) rest = rest[1..];
            if (rest.len == 0) break;
            if (rest[0].contains(item.rowid)) try within.append(gpa, item);
        }
        return within.toOwnedSlice(gpa);
    }

    /// Computes which rowids the conditions let through in the table with this index, if they limit them.
    fn limitRowids(self: *Scan, table: usize) Error!void {
        const level = &self.levels[table];
        const conditions = &self.plan.conditions.by_table[table];
        const memory = &level.memory;
        const arena = memory.uncounted();
        level.is_prepared = true;
        const searched = conditions.searched();
        level.conditions = searched;
        if (conditions.lookup) |lookup| {
            level.conditions = try std.mem.concat(self.arena.allocator(), Expression, &.{ searched[0..lookup.condition], searched[lookup.condition + 1 ..] });
            return;
        }
        if (conditions.searches.len == 0) return;
        const is_decided = try arena.alloc(bool, searched.len);
        @memset(is_decided, false);
        for (conditions.searches) |*search| is_decided[search.condition] = search.is_exact;
        const gpa = memory.budget.gpa;
        var ranges: []const rowid_range.Range = try gpa.dupe(rowid_range.Range, rowid_range.everything);
        defer gpa.free(ranges);
        for (conditions.searches) |*search| {
            if (search.timing == .before_rows) try limitTo(gpa, &ranges, try search.set.ranges(gpa, memory));
        }
        if (conditions.matching == null) if (try rowid_range.knownValue(memory, conditions.searches)) |known| {
            // These need no other value of the row.
            const values = try arena.alloc(record.Value, self.plan.value_count);
            values[conditions.needs.by_table[0].rowid_place.?] = known.value;
            for (searched, is_decided, 0..) |*condition, is_exact, i| {
                if (i == known.condition or !is_exact or try evaluate.isTrue(memory, condition, values)) continue;
                gpa.free(ranges);
                ranges = &.{};
                level.is_left_out = true;
                break;
            }
        };
        for (conditions.searches) |*search| {
            if (search.timing != .at_first_row and search.timing != .with_rows) continue;
            const found = search.set.ranges(gpa, memory) catch |err| {
                if (err == error.OutOfMemory) return err;
                if (search.timing == .at_first_row) level.first_row_error = err;
                // It is computed again for each row, as the other conditions are.
                is_decided[search.condition] = false;
                continue;
            };
            try limitTo(gpa, &ranges, found);
        }
        for (conditions.checks) |*check| is_decided[check.condition] = true;
        const kept = self.arena.allocator();
        var undecided: std.ArrayList(Expression) = .empty;
        for (searched, is_decided) |condition, is_known| if (!is_known) try undecided.append(kept, condition);
        level.conditions = undecided.items;
        level.ranges = try kept.dupe(rowid_range.Range, ranges);
        // A list can be long, so do not hold what it took to compute it.
        memory.reset(.free_all);
    }

    /// Where the rows of the table with this index are for the current row of the tables before it. Returns null if that can be anywhere.
    fn findRanges(self: *Scan, table: usize) Error!?[]const rowid_range.Range {
        const level = &self.levels[table];
        const conditions = &self.plan.conditions.by_table[table];
        if (conditions.lookup) |lookup| {
            const rowid = try self.lookUp(table, lookup) orelse return &.{};
            level.looked_up = .{ .first = rowid, .last = rowid };
            return (&level.looked_up)[0..1];
        }
        if (!level.is_left_out) for (conditions.checks) |check| {
            const rowid = try self.lookUp(table, check) orelse return &.{};
            const ranges = level.ranges.?;
            if (ranges.len == 0 or !ranges[0].contains(rowid)) return &.{};
        };
        return level.ranges;
    }

    /// Computes the rowid for the current row of the tables before this one. Returns null if there is none. If the value is refused but there cannot be any
    /// row, sets `has_no_rows`.
    fn lookUp(self: *Scan, table: usize, lookup: rowid_range.Lookup) Error!?i64 {
        return lookup.find(&self.levels[table].memory, self.levels[table - 1].values) catch |err| {
            if (err == error.OutOfMemory or !try self.hasEmptyTable(table)) return err;
            self.has_no_rows = true;
            return null;
        };
    }

    /// Whether the table with this index or a later one has no rows, as far as sqlite3 looks at that before it reads the first table. It does not do so for
    /// the first two tables, from the first `LEFT JOIN` on, and for a table without rowids. No cursor of these tables may be at a row that is still
    /// needed.
    fn hasEmptyTable(self: *Scan, table: usize) Error!bool {
        for (self.plan.conditions.by_table, self.origins.items, 0..) |*conditions, *origin, i| {
            if (conditions.matching != null) return false;
            if (i < @max(table, 2) or origin.subquery != null or origin.cursor.tree == .keys) continue;
            if (!try origin.cursor.first()) return true;
        }
        return false;
    }

    /// Leaves only what is also in `found` in `ranges`, and frees `found`. There can be many conditions beside a long list, so
    /// the ranges before each of them are not kept.
    fn limitTo(gpa: Allocator, ranges: *[]const rowid_range.Range, found: []const rowid_range.Range) Allocator.Error!void {
        defer gpa.free(found);
        const shared = try rowid_range.intersect(gpa, ranges.*, found);
        gpa.free(ranges.*);
        ranges.* = shared;
    }

    /// Moves the last table to its next row for which the conditions are true. When it has no more, moves the one before it and starts again with
    /// the last one, and so on. When the first one has no more, goes on with the rows that never matched in a `RIGHT JOIN`.
    fn nextJoined(self: *Scan, memory: *evaluate.Memory, is_first: bool) NextError!?[]record.Value {
        const last = self.levels.len - 1;
        var table = if (is_first) 0 else last;
        while (true) {
            if (!try self.advance(table)) {
                if (self.has_no_rows) return null;
                table = if (table > self.first_table) table - 1 else try self.startUnmatched() orelse return null;
                continue;
            }
            const values = try self.readConditions(table, if (table == last) memory else &self.levels[table].memory) orelse continue;
            if (table == last) return values;
            table += 1;
        }
    }

    /// Puts NULLs in the place of the tables before the next `RIGHT JOIN`, and returns the index of its table. Returns null if there is none.
    fn startUnmatched(self: *Scan) Error!?usize {
        const conditions = &self.plan.conditions;
        const table = for (conditions.by_table[self.first_table + 1 ..], self.first_table + 1..) |*of_table, table| {
            if (of_table.matching) |*matching| if (matching.join.is_right) break table;
        } else return null;
        for (self.levels[self.first_table..table]) |*level| level.is_null_row = true;
        self.first_table = table;
        const last_right = &conditions.last_right.?;
        if (table == last_right.table and last_right.of_nulls.len > 0) {
            const memory = &self.levels[table].memory;
            const values = try self.startRow(memory);
            @memset(values, .null);
            if (!try areTrue(memory, last_right.of_nulls, values)) return null;
        }
        return table;
    }

    /// Finds out which rows of the table with this index are read for the current row of the tables before, and goes to before the first one. Everything that the last time left is
    /// replaced, because a search can find rows one time and be no gain the next time.
    fn enter(self: *Scan, table: usize) Error!void {
        const level = &self.levels[table];
        const conditions = &self.plan.conditions.by_table[table];
        const is_backward = self.plan.tables[table].is_backward;
        if (conditions.index) |*search| if (search.needs_row) try self.findWithIndex(table, search);
        if (conditions.held) |*plan| try self.enterHeld(table, plan);
        if (level.held_walk != null) return;
        switch (level.found) {
            .anything => {
                // For a single rowid, the row before it is not needed.
                const is_single = conditions.lookup != null;
                const ranges = try self.findRanges(table);
                level.walk = if (ranges) |some| .{ .ranges = some, .is_backward = is_backward and !is_single } else null;
            },
            .rowids => |rowids| level.walk = .{ .ranges = rowids, .is_backward = is_backward, .has_every_row = true },
            .items => |items| {
                const search = &conditions.index.?;
                const path = switch (self.cursorOf(table).tree) {
                    inline else => |*tree| &tree.path,
                };
                if (level.item_walk) |*walk| walk.cursor.deinit();
                level.item_walk = .{ .items = items, .is_backward = is_backward, .cover = &search.cover.?, .cursor = .init(path.pager, path.usable_size, search.root_page) };
            },
            inline .rows, .keys => |*rows| rows.restart(),
            .ordered => {},
        }
    }

    /// Computes which rows of the table with this index are wanted for the current row of the tables before, and decides whether they are taken from `Level.held` or read.
    fn enterHeld(self: *Scan, table: usize, plan: *const HeldPlan) Error!void {
        const level = &self.levels[table];
        level.held_walk = null;
        level.wanted = .anything;
        // If a value was refused, that counts as soon as there is a row, whether the other conditions are true for it or not.
        if (level.first_row_error != null) return;
        level.wanted_memory.reset(.{ .retain_with_limit = retained_size });
        level.wanted = try plan.compute(&level.memory, &level.wanted_memory, self.levels[table - 1].values);
        // The rows still have to add to what the statement can hold, so all of them are read.
        if (self.avoided == .indexes) return;
        self.uses_index = true;
        if (level.held == null) level.held = .init(level.memory.budget, plan);
        const held = &level.held.?;
        switch (level.wanted) {
            .anything => {},
            .nothing => {
                level.held_walk = .none;
                return;
            },
            .key => |key| if (held.state == .complete) {
                level.held_walk = held.find(key);
                return;
            },
        }
        switch (held.state) {
            // If it was being filled, the table was not read to its end.
            .empty, .filling => held.start(),
            .complete, .given_up => {},
        }
    }

    /// Moves to the next row of `Level.held_walk`. Returns false when there are no more. The cursor is at the row only if that has to be read.
    fn nextHeld(self: *Scan, table: usize) Error!bool {
        const level = &self.levels[table];
        if (self.origins.items[table].subquery) |run| {
            const row = level.held_walk.?.next(&level.held.?) orelse return false;
            return run.goTo(@intCast(row.place.rowid));
        }
        const cursor = self.cursorOf(table);
        const row = level.held_walk.?.next(&level.held.?) orelse {
            if (level.item_walk) |*walk| walk.cursor.path.reset(.none);
            switch (cursor.tree) {
                inline else => |*tree| tree.path.reset(.none),
            }
            return false;
        };
        if (row.values != null) return true;
        if (level.found == .items) {
            const walk = &level.item_walk.?;
            try walk.cursor.goTo(row.place.item.?);
            walk.rowid = row.place.rowid;
        } else switch (cursor.tree) {
            .rows => |*rows| if (try rows.seek(row.place.rowid) != .exact) return error.Corrupt,
            .keys => |*keys| try keys.goTo(row.place.item.?),
        }
        return true;
    }

    /// Whether the current row of the table with this index can meet the conditions, as far as `Level.wanted` tells. `values` has what the conditions need. Keeps the row if `Level.held` is being filled.
    /// The conditions are not computed for a row that is not wanted, so that it makes no difference for what is refused whether the rows are kept.
    fn isWanted(self: *Scan, table: usize, memory: *evaluate.Memory, values: []const record.Value) Error!bool {
        const level = &self.levels[table];
        const plan = if (self.plan.conditions.by_table[table].held) |*plan| plan else return true;
        if (level.held_walk != null) return true;
        const arena = memory.uncounted();
        const key = try plan.keyOf(arena, values) orelse {
            if (level.held) |*held| held.giveUp();
            return true;
        };
        if (level.held) |*held| if (held.state == .filling) try self.hold(table, arena, key);
        return switch (level.wanted) {
            .anything => true,
            .nothing => false,
            .key => |wanted| plan.isSame(key, wanted),
        };
    }

    /// Adds the current row to `Level.held`.
    fn hold(self: *Scan, table: usize, arena: Allocator, key: []const record.Value) Error!void {
        const level = &self.levels[table];
        const held = &level.held.?;
        // Its rows are in memory already, so only their places are kept.
        if (self.origins.items[table].subquery != null) return held.addPlace(key, level.row_number, .{ .rowid = @intCast(level.row_number), .item = null });
        if (level.found == .items) {
            const walk = &level.item_walk.?;
            return held.add(arena, key, level.row_number, .{ .rowid = walk.rowid, .item = walk.cursor.itemPlace() }, try walk.cursor.path.contentReader(), held.plan.in_item);
        }
        const place: HeldRows.Place, const content = switch (self.cursorOf(table).tree) {
            .rows => |*rows| .{ .{ .rowid = rows.currentRowid(), .item = null }, try rows.path.contentReader() },
            .keys => |*keys| .{ .{ .rowid = 0, .item = keys.itemPlace() }, try keys.path.contentReader() },
        };
        try held.add(arena, key, level.row_number, place, content, held.plan.in_row);
    }

    /// Moves the table with this index to its next row, or to its first one if it is at none. If a `LEFT JOIN` found no row that matches, the
    /// row of NULLs comes after the last one. Returns false when there are no more rows, and then it is at none.
    fn advance(self: *Scan, table: usize) NextError!bool {
        const level = &self.levels[table];
        if (!level.is_prepared) try self.prepare(table, null);
        if (level.is_null_row) {
            level.is_null_row = false;
            level.is_at_row = false;
            return false;
        }
        const is_first = !level.is_at_row;
        if (is_first) {
            level.has_match = false;
            try self.enter(table);
            if (self.has_no_rows) return false;
        }
        level.is_at_row = if (level.held_walk != null)
            try self.nextHeld(table)
        else if (self.origins.items[table].subquery) |run|
            // The first table is read only once.
            try if (is_first) run.first(table == 0, self.keeps_rows) else run.next()
        else
            try self.moveCursor(table, is_first);
        if (!level.is_at_row) {
            if (level.held_walk == null) if (level.held) |*held| held.finish();
            // While the rows that never matched are given, the table is not read for a row before it.
            const is_left = if (self.plan.conditions.by_table[table].matching) |*matching| matching.join.is_left else false;
            level.is_null_row = is_left and !level.has_match and table != self.first_table;
            level.is_at_row = level.is_null_row;
            return level.is_null_row;
        }
        level.row_number = if (level.held_walk) |*walk| walk.row.number else if (is_first) 0 else level.row_number + 1;
        if (table == 0) level.counted.clearRetainingCapacity();
        return level.first_row_error orelse true;
    }

    /// The part of `advance` that moves the cursor of a table of the file.
    fn moveCursor(self: *Scan, table: usize, is_first: bool) NextError!bool {
        const level = &self.levels[table];
        const cursor = self.cursorOf(table);
        const is_backward = self.plan.tables[table].is_backward;
        return switch (level.found) {
            .anything, .rowids => if (level.walk) |*walk|
                try walk.next(cursor)
            else if (is_backward)
                try if (is_first) cursor.last() else cursor.previous()
            else
                try if (is_first) cursor.first() else cursor.next(),
            .items => try level.item_walk.?.next(),
            .ordered => |*walk| try walk.next(cursor),
            inline .rows, .keys => |*rows| try rows.next(&cursor.tree.keys),
        };
    }

    /// Forgets what `memory` has of the previous row. Returns room for the values of the current one, with those of this table and of
    /// the ones before it that the conditions need. Returns null if a condition of this table is not true, or if only rows that never matched are
    /// wanted and this one did.
    fn readConditions(self: *Scan, table: usize, memory: *evaluate.Memory) Error!?[]record.Value {
        const values = try self.startRow(memory);
        const needs_unmatched = table > 0 and table == self.first_table;
        if (needs_unmatched) @memset(values, .null) else if (table > 0) @memcpy(values, self.levels[table - 1].values);
        const level = &self.levels[table];
        const conditions = &self.plan.conditions.by_table[table];
        if (needs_unmatched and level.hasMatched()) {
            try self.computeMatched(table, memory, values);
            return null;
        }
        if (conditions.matching) |*matching| {
            try self.read(memory, &matching.needs, values);
            if (!level.is_null_row and !needs_unmatched) {
                if (!try self.isWanted(table, memory, values)) return null;
                if (!try areTrue(memory, level.conditions, values)) return null;
                level.has_match = true;
                if (matching.join.is_right) try level.keepMatch();
            }
        }
        try self.read(memory, &conditions.needs, values);
        if (conditions.matching == null and !try self.isWanted(table, memory, values)) return null;
        if (!try areTrue(memory, if (conditions.matching == null) level.conditions else conditions.by_row, values)) return null;
        try self.read(memory, &conditions.later_needs, values);
        level.values = values;
        return values;
    }

    /// Computes what sqlite3 does for a row that matched in a `RIGHT JOIN` when it looks for those that did not. This matters only if it is refused.
    fn computeMatched(self: *Scan, table: usize, memory: *evaluate.Memory, values: []record.Value) Error!void {
        const last_right = &self.plan.conditions.last_right.?;
        if (table != last_right.table or last_right.by_row.len == 0) return;
        const conditions = &self.plan.conditions.by_table[table];
        try self.read(memory, &conditions.matching.?.needs, values);
        try self.read(memory, &conditions.needs, values);
        _ = try areTrue(memory, last_right.by_row, values);
    }

    /// Forgets the previous row, and returns room for the values of the next one.
    fn startRow(self: *const Scan, memory: *evaluate.Memory) Allocator.Error![]record.Value {
        memory.reset(.{ .retain_with_limit = retained_size });
        return memory.uncounted().alloc(record.Value, self.plan.value_count);
    }

    /// Stops at the first condition that is not true.
    fn areTrue(memory: *evaluate.Memory, conditions: []const Expression, values: []const record.Value) evaluate.Error!bool {
        for (conditions) |*condition| if (!try evaluate.isTrue(memory, condition, values)) return false;
        return true;
    }
};

/// Values that have to be read from a row before something can be computed. The place of a value is
/// the one that `evaluate.Expression` knows it by.
pub const Needs = struct {
    /// Only the tables that something has to be read from.
    by_table: []const TableNeeds,
    purpose: Purpose,

    /// Nothing has to be read.
    pub const none: Needs = .{ .by_table = &.{}, .purpose = .row };

    /// What the values are needed for. Each part of a statement that reads values of its own has another one, because a row can be needed for
    /// one of them long before it is for the next.
    pub const Purpose = enum {
        /// Not for its values, but because the conditions keep it.
        row,
        matching,
        conditions,
        later_conditions,
        keys,
        columns,
        group_terms,
        arguments,
        /// What is beside the aggregate functions.
        group_values,
        /// For one column of the result alone. There is only one table then, and this is asked for only once for each row and column, so it always counts.
        one_column,
    };

    /// For the places from `start` to `end`. `sources` are those of all places.
    pub fn init(arena: Allocator, definitions: []const *const Definition, sources: []const evaluate.Source, start: usize, end: usize, purpose: Purpose) Allocator.Error!Needs {
        const places = try arena.alloc(usize, end - start);
        for (places, start..) |*place, number| place.* = number;
        return ofPlaces(arena, definitions, sources, places, purpose);
    }

    /// For some of the places.
    pub fn ofPlaces(arena: Allocator, definitions: []const *const Definition, sources: []const evaluate.Source, places: []const usize, purpose: Purpose) Allocator.Error!Needs {
        var by_table: std.ArrayList(TableNeeds) = .empty;
        for (definitions, 0..) |definition, table| {
            const found: TableNeeds = try .init(arena, table, definition, sources, places);
            if (found.stored.len > 0 or found.rowid_place != null) try by_table.append(arena, found);
        }
        return .{ .by_table = by_table.items, .purpose = purpose };
    }
};

/// What has to be read from the row of one table.
const TableNeeds = struct {
    /// The index in `Plan.tables`.
    table: usize,
    /// In the order in which they are in the content of the row.
    stored: []const Stored,
    /// The place of the rowid, if it is needed.
    rowid_place: ?usize,

    const Stored = struct {
        /// Which value of the content it is, counting from 0.
        position: usize,
        place: usize,
        column: *const Column,
    };

    /// Takes those of `places` whose source is the table with this index.
    fn init(arena: Allocator, table: usize, definition: *const Definition, sources: []const evaluate.Source, places: []const usize) Allocator.Error!TableNeeds {
        var stored: std.ArrayList(Stored) = .empty;
        var rowid_place: ?usize = null;
        for (places) |place| {
            const source = sources[place];
            if (source.table() != table) continue;
            switch (source) {
                .rowid => rowid_place = place,
                .aggregate, .key => unreachable, // These are computed, not read.
                .column => |column| try stored.append(arena, .{
                    // When the primary key of a `WITHOUT ROWID` table stores the same column twice, this is
                    // the first one. Only a generated column can be missing, and such a table was refused.
                    .position = std.mem.findScalar(usize, definition.record_columns, column.index).?,
                    .place = place,
                    .column = &definition.columns[column.index],
                }),
            }
        }
        std.mem.sortUnstable(Stored, stored.items, {}, struct {
            fn isBefore(_: void, a: Stored, b: Stored) bool {
                return a.position < b.position;
            }
        }.isBefore);
        return .{ .table = table, .stored = stored.items, .rowid_place = rowid_place };
    }

    /// Makes the values those of a row of NULLs.
    fn setNulls(self: *const TableNeeds, values: []record.Value) void {
        if (self.rowid_place) |place| values[place] = .null;
        for (self.stored) |stored| values[stored.place] = .null;
    }

    /// Reads the values from the current row of `cursor` to their places in `values`. They are valid
    /// until the cursor moves or `arena` is freed. Damage in a part of the row that is not needed is
    /// not noticed.
    fn read(self: *const TableNeeds, arena: Allocator, cursor: *const Cursor, values: []record.Value) Cursor.Error!void {
        if (self.rowid_place) |place| values[place] = .{ .integer = cursor.rowid().? }; // Only tables with rowids have the name.
        if (self.stored.len == 0) return;
        const content = switch (cursor.tree) {
            inline else => |*tree| try tree.path.contentReader(),
        };
        const local = content.payload.local;
        var ranges = content.forward();
        const header_len = try record.Fields.headerLen(local, content.payload.len);
        const header = if (header_len <= local.len) local[0..header_len] else header: {
            const bytes = try arena.alloc(u8, header_len);
            try ranges.read(bytes, 0);
            break :header bytes;
        };
        var fields: record.Fields = try .init(header, content.payload.len);
        var position: usize = 0;
        for (self.stored) |stored| {
            // A row that is older than the column has no value for it.
            const found: ?record.Field = while (try fields.next()) |field| {
                defer position += 1;
                if (position == stored.position) break field;
            } else null;
            const value = if (found) |field| value: {
                if (field.offset + field.len <= local.len) break :value try field.decode(local[field.offset..][0..field.len]);
                const bytes = try arena.alloc(u8, field.len);
                try ranges.read(bytes, @intCast(field.offset));
                break :value try field.decode(bytes);
            } else try missingValue(arena, stored.column.*);
            values[stored.place] = Cursor.convertStored(value, stored.column.*);
        }
    }

    /// Like `read`, but from a row that was kept in memory.
    fn takeHeld(self: *const TableNeeds, plan: *const HeldPlan, held: []const record.Value, rowid: i64, values: []record.Value) void {
        if (self.rowid_place) |place| values[place] = .{ .integer = rowid };
        for (self.stored) |stored| values[stored.place] = held[plan.places[stored.position].?];
    }

    /// Whether `readItem` can be used.
    fn isIn(self: *const TableNeeds, cover: *const index_search.Search.Cover) bool {
        for (self.stored) |stored| if (cover.positions[stored.position] == null) return false;
        return true;
    }

    /// Like `read`, but from the item of an index that `cursor` is at, which belongs to the row with this rowid. An item stores a real number that is an integer in the same way
    /// as a row does.
    fn readItem(self: *const TableNeeds, arena: Allocator, cursor: *const IndexCursor, cover: *const index_search.Search.Cover, rowid: i64, values: []record.Value) Cursor.Error!void {
        if (self.rowid_place) |place| values[place] = .{ .integer = rowid };
        if (self.stored.len == 0) return;
        const places = try arena.alloc(?usize, cover.value_count);
        @memset(places, null);
        for (self.stored) |stored| places[cover.positions[stored.position].?] = stored.place;
        try cursor.readValues(arena, places, values);
        for (self.stored) |stored| values[stored.place] = Cursor.convertStored(values[stored.place], stored.column.*);
    }
};

/// Goes through items of an index that have all that is needed from their rows, in the order of the table.
const ItemWalk = struct {
    /// Those that are not finished, in the order of the table. The next one is the first, or the last if the table is read backward.
    items: []const index_search.FoundItem,
    is_backward: bool,
    cover: *const index_search.Search.Cover,
    /// One of the index, at the current item.
    cursor: IndexCursor,
    /// That of the current item. 0 if the table has no rowids.
    rowid: i64 = undefined,

    /// Returns false when there are no more items.
    fn next(self: *ItemWalk) Cursor.Error!bool {
        if (self.items.len == 0) {
            self.cursor.path.reset(.none);
            return false;
        }
        const last = self.items.len - 1;
        const item = self.items[if (self.is_backward) last else 0];
        self.items = if (self.is_backward) self.items[0..last] else self.items[1..];
        try self.cursor.goTo(item.place);
        self.rowid = item.rowid;
        return true;
    }
};

/// Goes through items of an index in their order, or its reverse, and finds their rows only if they are needed.
const OrderedWalk = struct {
    items: index_search.Items,
    ordered: *const index_search.Ordered,
    /// One of the index, at the current item.
    cursor: IndexCursor,
    /// The items with other rowids are left out.
    ranges: []const rowid_range.Range,
    cost: Cost,
    /// How much `cost` can be before there is no next row. null as long as it is not known, which does not matter for `free_pages`.
    page_limit: ?u64,
    /// That of the current item. 0 if the table has no rowids.
    rowid: i64 = 0,
    /// Whether the cursor of the table is at the row of the current item.
    has_row: bool = false,

    /// Which pages can be more than reading the whole table would take.
    const Cost = union(enum) {
        /// None that matter.
        nothing,
        /// All pages, because those of the table are read in any order. This is what `Pager.read_count` was at the start.
        pages: u64,
        /// The overflow pages of all items so far. Less of a long value fits in an item than in a row of the table. The other pages of the index are fewer than those of the table.
        overflow: u64,
    };

    /// How many pages can be read in vain, however small the table is.
    const free_pages = 32;

    /// How many pages can be read in vain, if it turns out that the whole table has to be read after all. `table` may be at no row that is still needed, and is at none after this.
    fn pageLimit(table: *Cursor) Cursor.Error!u64 {
        // This is only a guess, and the page can be one that the statement does not need.
        const is_found = table.first() catch |err| if (err == error.Corrupt) false else return err;
        if (!is_found) return free_pages;
        const path = switch (table.tree) {
            inline else => |*tree| &tree.path,
        };
        // An index that is read next can need the room in the cache.
        defer path.reset(.none);
        var leaf_count: u64 = 1;
        for (path.levels[0 .. path.depth - 1]) |*level| leaf_count *|= level.tree.cell_count + 1;
        return free_pages + @min(leaf_count, path.pager.page_count) / 8;
    }

    /// Returns false when there are no more items. `table` is the cursor of the table, and can be moved.
    fn next(self: *OrderedWalk, table: *Cursor) (Cursor.Error || error{OrderNotWorthIt})!bool {
        self.has_row = false;
        while (try self.items.next(&self.cursor)) {
            const spent = switch (self.cost) {
                .nothing => 0,
                .pages => |start| self.cursor.path.pager.read_count - start,
                .overflow => |*count| spent: {
                    count.* += try self.cursor.overflowPageCount();
                    break :spent count.*;
                },
            };
            if (spent > free_pages) {
                if (self.page_limit == null) self.page_limit = try pageLimit(table);
                if (spent > self.page_limit.?) return error.OrderNotWorthIt;
            }
            if (self.ordered.search.target != .rowid) return true;
            self.rowid = try self.cursor.readRowid(self.ordered.search.key_len);
            if (isWithin(self.ranges, self.rowid)) return true;
        }
        return false;
    }

    /// `ranges` are in ascending order.
    fn isWithin(ranges: []const rowid_range.Range, rowid: i64) bool {
        const at = std.sort.partitionPoint(rowid_range.Range, ranges, rowid, struct {
            fn endsBefore(wanted: i64, range: rowid_range.Range) bool {
                return range.last < wanted;
            }
        }.endsBefore);
        return at < ranges.len and ranges[at].contains(rowid);
    }

    /// Moves `table` to the row of the current item. If there is none, the file is corrupt.
    fn findRow(self: *OrderedWalk, arena: Allocator, table: *Cursor) Cursor.Error!void {
        if (self.has_row) return;
        switch (table.tree) {
            .rows => |*rows| if (try rows.seek(self.rowid) != .exact) return error.Corrupt,
            .keys => |*keys| try self.ordered.seekRowOf(arena, &self.cursor, keys),
        }
        self.has_row = true;
    }
};

/// Moves a cursor through the rows whose rowids are in some ranges, and reads no page for others than it needs to
/// find these.
const Walk = struct {
    /// Those that are not finished. The current one is the first, or the last if the table is read backward.
    ranges: []const Range,
    is_backward: bool,
    /// Whether there has to be a row with each rowid in the ranges. If one is missing, the file is corrupt.
    has_every_row: bool = false,
    /// Whether the cursor is at a row of the current range.
    is_inside: bool = false,

    const Range = rowid_range.Range;

    /// Returns false when there are no more rows.
    fn next(self: *Walk, cursor: *Cursor) Cursor.Error!bool {
        while (self.ranges.len > 0) {
            const range = self.ranges[if (self.is_backward) self.ranges.len - 1 else 0];
            const nearest = self.nearestRowid(cursor, range);
            const found = if (self.is_inside) try self.step(cursor, range) else try self.enter(cursor, range);
            self.is_inside = found and range.contains(cursor.rowid().?);
            if (self.has_every_row) if (nearest) |rowid| if (!self.is_inside or cursor.rowid().? != rowid) return error.Corrupt;
            if (self.is_inside) return true;
            self.ranges = if (self.is_backward) self.ranges[0 .. self.ranges.len - 1] else self.ranges[1..];
        }
        return false;
    }

    /// The rowid that the next row has if none is missing. null after the last one of the range.
    fn nearestRowid(self: *const Walk, cursor: *const Cursor, range: Range) ?i64 {
        const first, const last = if (self.is_backward) .{ range.last, range.first } else .{ range.first, range.last };
        if (!self.is_inside) return first;
        const rowid = cursor.rowid().?;
        if (rowid == last) return null;
        return if (self.is_backward) rowid - 1 else rowid + 1;
    }

    fn enter(self: *const Walk, cursor: *Cursor, range: Range) Cursor.Error!bool {
        if (!self.is_backward) return try cursor.seek(range.first) != .none;
        return switch (try cursor.seek(range.last)) {
            .exact => true,
            .greater => cursor.previous(),
            .none => cursor.last(),
        };
    }

    fn step(self: *const Walk, cursor: *Cursor, range: Range) Cursor.Error!bool {
        // The next row can be on another page, and is not needed.
        if (cursor.rowid().? == if (self.is_backward) range.first else range.last) return false;
        return if (self.is_backward) cursor.previous() else cursor.next();
    }
};
