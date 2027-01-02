//! Tells what a `SELECT` in a `FROM` has in common with a table, and gives its rows to `scan.zig` one by one.
//!
//! Its columns have names, and most also have an affinity and a collation, so that comparisons with them have the answers of sqlite3 3.55. There is no rowid.
//!
//! * The name is the one after `AS`, or that of the column if the expression is only a name. Otherwise, it is the expression as it is written. If an earlier column has the same name, a `:1` comes after it, or the
//!   first number that is still free. The names are those of the first of several combined `SELECT`s.
//! * The affinity is that of the expression: a column or a `CAST` has one, and other expressions have none. With combined `SELECT`s, `compound.ColumnType` tells what it is.
//! * The collation is that of the expression, or else `BINARY`. Of combined `SELECT`s, only the first one counts.
//!
//! There are three ways to find the rows:
//!
//! * The tables of an ordinary `SELECT`, without groups, a `DISTINCT`, and the like, take its place in the `FROM` around it, and nothing here runs. `resolve.zig` does this.
//! * If the rows are needed only once, because the `SELECT` is the first table that is read, each one is given as soon as it is found, and nothing is kept here. Its columns are computed only when their
//!   values are asked for, as far as sqlite3 does this too: not if they decide which rows there are, and not beside a `LIMIT`.
//! * Otherwise the rows are found once, when the first one is needed, and all of them are kept. They count for `Database.Options.max_held`.
//!
//! As in sqlite3, each condition of the `WHERE` around it that is only about its columns is computed inside of it too, and there before anything else is done with a row: in its own `WHERE`, or with groups in its `HAVING`. This can find
//! its rows with an index, and nothing is computed for the others. In combined `SELECT`s, each of them compares its own column. So with `SELECT 1 AS x UNION ALL SELECT n FROM t`, the 1 is not equal to `'1'` there, even if `x` has the
//! affinity of `n` outside. This is not done beside a `LIMIT`. If equal rows or values become one in there, which a `GROUP BY`, a `DISTINCT`, or an operator other than `UNION ALL` does, it is done only for a condition that has the same answer for all of them, as `having.zig` tells.
//!
//! A column whose value nobody needs is not computed, so a mistake in it is not noticed. As in sqlite3, that is not so for a `SELECT` with groups or a `DISTINCT`, and for those that are combined with anything but `UNION ALL`.
//! An `ORDER BY` without a `LIMIT` is ignored if another order or a join makes it useless.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Collation = @import("compare.zig").Collation;
const Column = @import("create_table.zig").Column;
const compound = @import("compound.zig");
const copyRow = @import("distinct.zig").copyRow;
const Definition = @import("create_table.zig").Definition;
const Entry = @import("schema.zig").Entry;
const evaluate = @import("evaluate.zig");
const having_conditions = @import("having.zig");
const Database = @import("database.zig").Database;
const FaultStorage = @import("fault_storage.zig").FaultStorage;
const Fixture = @import("database_fixture.zig").Fixture;
const Plan = @import("query.zig").Plan;
const PlanError = @import("query.zig").PlanError;
const PlanRows = @import("query.zig").PlanRows;
const resolve = @import("resolve.zig");
const scan = @import("scan.zig");
const Storage = @import("storage.zig").Storage;
const WatchedLock = @import("query.zig").WatchedLock;
const Select = @import("sql_select.zig").Select;
const Conditions = @import("conditions.zig").Conditions;
const Resolved = resolve.Expression;
const Value = @import("record.zig").Value;
const Written = @import("sql_expression.zig").Expression;
const testing = std.testing;
const eqlName = std.ascii.eqlIgnoreCase;

/// How many `SELECT`s can be inlined in each other. The ones around these are tables of their own.
pub const max_inlined_depth = 8;

/// The most parts, as `resolve.max_parts` counts them, that a column of a `SELECT` that is inlined can have. Without this, a short text could stand for a very large or a very deep expression.
pub const max_inlined_parts = 200;

/// The most parts that the conditions from outside that are computed inside too can have together for one `SELECT`. Each name counts as the largest column. The others are computed only outside. Without this, a
/// condition could get twice as large each time that it goes one `SELECT` further in.
const max_pushed_parts = 20_000;

/// What each `SELECT` in a `FROM` counts for `resolve.max_parts`. It needs about as much memory.
pub const parts_of_each = 200;
/// The same for each column of one.
pub const parts_of_column = 8;

/// From this column on, sqlite3 knows only whether any of them is needed.
const first_shared_bit = 63;

/// A `SELECT` in a `FROM`.
pub const Subquery = struct {
    /// Where it is in `Set.list`.
    index: usize,
    select: *const Select,
    /// Stands for the row of `sqlite_schema` that a table has. Only its `indexes` count, and there are none.
    entry: Entry,
    /// Its columns. It counts as `WITHOUT ROWID`, so that nothing looks for a rowid.
    definition: Definition,
    /// Whether the rows are only those of its tables for which the conditions are true, each once, with at most an order or a `LIMIT`.
    is_simple: bool,
    /// Whether the rows come in a certain order, or are limited. This can also be written in a `SELECT` in its own `FROM` that is inlined, because that one's `ORDER BY` and `LIMIT` become those of this one.
    has_order: bool,
    limit: Limit,
    /// Whether an `ORDER BY` decides which rows the `LIMIT` lets through. That is so only if both are written in the same `SELECT`. An order from further inside than the `LIMIT` promises nothing.
    limit_has_order: bool,
    /// How many `SELECT`s inside of it are inlined in each other.
    inlined_depth: usize,
    /// How many parts its largest column has.
    largest_column: usize,
    /// Whether it has only one table, which has something that is never NULL in a row.
    has_presence: bool,
    /// Which conditions from outside leave out the same rows inside.
    takes: Takes,
    /// For each column, whether its collation is `BINARY` in every `SELECT`.
    are_binary: []const bool,
    /// Whether sqlite3 puts the tables of each of its `SELECT`s in the place of it, at least if nothing outside is in the way.
    is_flat: bool,
    /// Whether that is so where it is now, so that a column is computed only when its value is needed.
    is_lazy: bool = false,
    /// Whether it is a simple one on the left side of a `RIGHT` or `FULL JOIN`. If it has only one table, sqlite3 puts that in its place, and then computes no condition inside of that one.
    is_before_right: bool = false,
    /// The conditions from outside that are computed inside too. Every column in them is one of this.
    pushed: []const *const Resolved = &.{},
    /// Whether the `SELECT` around it makes its `ORDER BY` useless.
    loses_order: bool = false,
    /// Whether a plan reads it as a table of its own.
    is_read: bool = false,
    /// For each column, whether a plan needs the value.
    used: []bool,
    /// How to find the rows. It is there once everything around it is planned, if `is_read`.
    plan: ?*Plan = null,

    const Limit = enum { none, without_offset, with_offset };

    const Takes = enum {
        none,
        /// Those that have the same answer for equal values.
        same_for_equal,
        all,
    };

    /// Whether the `ORDER BY` changes nothing in `outer`, which has this in its `FROM`. This is when sqlite3 ignores it.
    pub fn losesOrderIn(self: *const Subquery, outer: *const Select) bool {
        if (!self.has_order or self.limit_has_order) return false;
        return (outer.order_by.len > 0 or outer.from.len > 1) and !callsInResult(outer, needsOrder);
    }

    /// Tells that the value of a column is needed.
    pub fn use(self: *Subquery, column: usize) void {
        if (column < first_shared_bit) self.used[column] = true else @memset(self.used[first_shared_bit..], true);
    }
};

/// Every `SELECT` in a `FROM` of one statement.
pub const Set = struct {
    gpa: Allocator,
    /// Owns everything here but the plans.
    arena: std.heap.ArenaAllocator,
    /// Each one comes before the one that it is in.
    list: std.ArrayList(*Subquery) = .empty,
    by_select: std.AutoHashMapUnmanaged(*const Select, *Subquery) = .empty,
    /// What all of them count for `resolve.max_parts`.
    part_count: usize = 0,

    /// For a statement without any. Only `find` can be called.
    pub const none: Set = .{ .gpa = undefined, .arena = undefined };

    /// Finds out everything about the `SELECT`s in the `FROM`s of `select` that does not depend on what is around them. Returns null if there are none. The names in them are looked up, so mistakes in
    /// these are found. `entries` and `variables` are as for `Plan.init`.
    pub fn create(gpa: Allocator, select: *const Select, entries: []const Entry, variables: []const Value) PlanError!?*Set {
        if (!hasSubquery(select)) return null;
        const self = try gpa.create(Set);
        self.* = .{ .gpa = gpa, .arena = .init(gpa) };
        errdefer self.destroy();
        var found: std.ArrayList(*const Select) = .empty;
        try self.collect(select, &found);
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        for (found.items) |inner| {
            _ = scratch.reset(.{ .retain_with_limit = scan.retained_size });
            try self.describe(scratch.allocator(), inner, .{ .entries = entries, .subqueries = self }, variables);
        }
        return self;
    }

    /// Frees everything, also the plans.
    pub fn destroy(self: *Set) void {
        const gpa = self.gpa;
        for (self.list.items) |one| if (one.plan) |plan| {
            plan.deinit();
            gpa.destroy(plan);
        };
        self.arena.deinit();
        gpa.destroy(self);
    }

    /// Returns null if `select` is none of these.
    pub fn find(self: *const Set, select: *const Select) ?*Subquery {
        return self.by_select.get(select);
    }

    /// Makes the plans of those that are read. Call it once, after the statement around all of them was planned.
    pub fn planAll(self: *Set, entries: []const Entry, variables: []const Value) PlanError!void {
        // What is around each one comes first, so it is known then which columns are needed.
        var i = self.list.items.len;
        while (i > 0) {
            i -= 1;
            const one = self.list.items[i];
            if (!one.is_read) continue;
            const select = if (one.loses_order) try self.withoutOrder(one.select) else one.select;
            one.plan = try self.planOf(one, select, entries, variables);
            try self.count(one.plan.?.part_count);
        }
    }

    fn planOf(self: *Set, one: *const Subquery, select: *const Select, entries: []const Entry, variables: []const Value) PlanError!*Plan {
        const plan = try self.gpa.create(Plan);
        errdefer self.gpa.destroy(plan);
        plan.* = try .initInner(self.gpa, select, .{ .entries = entries, .subqueries = self }, variables, .{ .used = one.used, .inner = one });
        return plan;
    }

    /// Whether planning again can give a better plan for any of them.
    pub fn canImprove(self: *const Set) bool {
        for (self.list.items) |one| if (one.plan) |plan| if (plan.canImprove()) return true;
        return false;
    }

    fn withoutOrder(self: *Set, select: *const Select) Allocator.Error!*const Select {
        const copy = try self.arena.allocator().create(Select);
        copy.* = select.*;
        copy.order_by = &.{};
        return copy;
    }

    fn count(self: *Set, parts: usize) error{StatementTooLarge}!void {
        // Neither is ever much more than `resolve.max_parts`, so the sum fits.
        self.part_count += parts;
        if (self.part_count > resolve.max_parts) return error.StatementTooLarge;
    }

    /// Adds the `SELECT`s in the `FROM`s of `select`, each one after those inside of it. The parser keeps them from being so deep in each other that this would need too much of the stack.
    fn collect(self: *Set, select: *const Select, found: *std.ArrayList(*const Select)) (Allocator.Error || error{StatementTooLarge})!void {
        for (select.from) |*source| if (source.object == .select) {
            try self.collect(source.object.select, found);
            try self.count(parts_of_each);
            try found.append(self.arena.allocator(), source.object.select);
        };
        for (select.rest) |*operand| try self.collect(&operand.select, found);
    }

    fn describe(self: *Set, scratch: Allocator, select: *const Select, scope: resolve.Scope, variables: []const Value) PlanError!void {
        const arena = self.arena.allocator();
        var inlined_depth: usize = 0;
        var largest_column: usize = 0;
        var has_presence = false;
        const is_simple = isSimple(select);
        var has_order = select.order_by.len > 0;
        var limit = if (select.limit) |*limit| limitOf(limit.offset != null) else .none;
        var limit_has_order = select.order_by.len > 0 and select.limit != null;
        const described: []const compound.Combination.Column = if (select.rest.len > 0)
            try compound.Combination.describe(self.gpa, scratch, select, scope, variables)
        else columns: {
            const query = try scratch.create(resolve.Query);
            query.* = try resolve.resolveInOrder(scratch, select, scope, null);
            const definitions = try scratch.alloc(*const Definition, query.tables.len);
            for (definitions, query.tables) |*definition, *table| definition.* = table.definition;
            var preparer: evaluate.Preparer = .{ .arena = scratch, .definitions = definitions, .variables = variables };
            const columns = try scratch.alloc(compound.Combination.Column, query.columns.len);
            for (columns, query.columns) |*column, *resolved| {
                column.* = .{ .name = resolved.outer_name };
                try column.add(&preparer, resolved);
                // If this is inlined and nobody needs the column, nothing else looks at it. sqlite3 still finds a function that does not exist, and the like.
                if (is_simple) _ = try preparer.prepareTerm(&resolved.expression, false);
            }
            // The same goes for an `ORDER BY` that is ignored, but nobody looks for its collations.
            var aggregates: evaluate.Aggregates = .{ .arguments = &preparer };
            var results: evaluate.Preparer = .{ .arena = scratch, .definitions = definitions, .variables = variables, .aggregates = if (isGrouped(select)) &aggregates else null };
            for (query.order_by) |*term| _ = results.prepareTerm(&term.expression, false) catch |err| if (err != error.UnknownCollation) return err;
            for (select.from) |*source| if (source.object == .select) {
                const inner = scope.subqueries.find(source.object.select).?;
                const is_table = for (query.tables) |*table| {
                    if (table.subquery == inner) break true;
                } else false;
                if (!is_table) inlined_depth = @max(inlined_depth, 1 + inner.inlined_depth);
            };
            has_order = query.order_by.len > 0;
            limit = if (query.limit) |*one| limitOf(one.offset != null) else .none;
            // A `LIMIT` that is not written here comes from the only one in the `FROM`, and so does its order.
            if (select.limit == null and limit != .none) limit_has_order = scope.subqueries.find(select.from[0].object.select).?.limit_has_order;
            has_presence = query.tables.len == 1 and query.tables[0].subquery == null;
            break :columns columns;
        };

        for (described) |*one| largest_column = @max(largest_column, one.part_count);
        const count_of_columns = described.len;
        try self.count(count_of_columns * parts_of_column);
        const columns = try arena.alloc(Column, count_of_columns);
        var names: Names = .{ .arena = arena };
        for (columns, described, 0..) |*column, *one, i| {
            if (one.first_collation) |collation| _ = try Collation.parse(collation);
            const affinity = one.type.affinityOfAll();
            column.* = .{
                .name = try names.add(one.name, i),
                .declared_type = null,
                .affinity = affinity orelse .blob,
                .has_affinity = affinity != null,
                .collation = if (one.first_collation) |collation| try arena.dupe(u8, collation) else "BINARY",
            };
        }
        const are_binary = try arena.alloc(bool, columns.len);
        for (are_binary, described) |*is_binary, *one| is_binary.* = !one.has_other_collation;
        const record_columns = try arena.alloc(usize, columns.len);
        for (record_columns, 0..) |*index, i| index.* = i;
        const used = try arena.alloc(bool, columns.len);
        @memset(used, false);
        const definition: Definition = .{
            .columns = columns,
            .primary_key = &.{},
            .rowid_alias = null,
            .record_columns = record_columns,
            .without_rowid = true,
            .autoincrement = false,
            .strict = false,
            .has_check = false,
            .has_foreign_key = false,
        };
        const result = try arena.create(Subquery);
        result.* = .{
            .index = self.list.items.len,
            .select = select,
            .entry = .{ .object = .view, .name = "", .table_name = "", .root_page = 0, .sql = null },
            .definition = definition,
            .is_simple = is_simple,
            .has_order = has_order,
            .limit = limit,
            .limit_has_order = limit_has_order,
            .inlined_depth = inlined_depth,
            .largest_column = largest_column,
            .has_presence = has_presence,
            .takes = if (limit == .none) takenBy(select, are_binary) else .none,
            .are_binary = are_binary,
            .is_flat = limit == .none and isFlat(select, described),
            .used = used,
        };
        try self.list.append(arena, result);
        try self.by_select.put(arena, select, result);
    }

    fn isFlat(select: *const Select, columns: []const compound.Combination.Column) bool {
        if (!isPlain(select)) return false;
        if (select.rest.len > 0 and select.order_by.len > 0) return false;
        for (select.rest) |*operand| if (operand.operator != .union_all or !isPlain(&operand.select)) return false;
        for (columns) |*column| if (column.has_other_affinity) return false;
        return true;
    }

    fn limitOf(has_offset: bool) Subquery.Limit {
        return if (has_offset) .with_offset else .without_offset;
    }

    /// For one without a `LIMIT`.
    fn takenBy(select: *const Select, are_binary: []const bool) Subquery.Takes {
        for (select.rest) |*operand| if (operand.operator != .union_all) return if (std.mem.allEqual(bool, are_binary, true)) .same_for_equal else .none;
        if (select.is_distinct or isGrouped(select)) return .same_for_equal;
        for (select.rest) |*operand| if (operand.select.is_distinct or isGrouped(&operand.select)) return .same_for_equal;
        return .all;
    }

    fn isSimple(select: *const Select) bool {
        return select.rest.len == 0 and isPlain(select);
    }

    /// The part of `isSimple` that is about one `SELECT` of several.
    fn isPlain(select: *const Select) bool {
        if (select.is_distinct or select.from.len == 0 or isGrouped(select)) return false;
        for (select.from) |*source| switch (source.join) {
            .right, .full => return false,
            .inner, .cross, .left => {},
        };
        return true;
    }
};

fn hasSubquery(select: *const Select) bool {
    for (select.from) |*source| if (source.object == .select) return true;
    for (select.rest) |*operand| for (operand.select.from) |*source| if (source.object == .select) return true;
    return false;
}

/// Gives each column a name of its own.
const Names = struct {
    arena: Allocator,
    known: std.HashMapUnmanaged([]const u8, void, Context, std.hash_map.default_max_load_percentage) = .empty,
    /// For a name that several columns have, the last number after it.
    last_numbers: std.HashMapUnmanaged([]const u8, usize, Context, std.hash_map.default_max_load_percentage) = .empty,

    const Context = struct {
        pub fn hash(_: Context, name: []const u8) u64 {
            var hasher: std.hash.Wyhash = .init(0);
            for (name) |byte| hasher.update(&.{std.ascii.toLower(byte)});
            return hasher.final();
        }

        pub fn eql(_: Context, a: []const u8, b: []const u8) bool {
            return eqlName(a, b);
        }
    };

    /// `index` is that of the column. If `written` is empty, and if that is `true` or `false`, sqlite3 makes one from it.
    fn add(self: *Names, written: []const u8, index: usize) Allocator.Error![]const u8 {
        const is_unusable = written.len == 0 or eqlName(written, "true") or eqlName(written, "false");
        const wanted = if (is_unusable) try std.fmt.allocPrint(self.arena, "column{d}", .{index + 1}) else try self.arena.dupe(u8, written);
        var name = wanted;
        if (self.known.contains(wanted)) {
            const base = withoutNumber(wanted);
            const last = (try self.last_numbers.getOrPutValue(self.arena, base, 0)).value_ptr;
            while (self.known.contains(name)) {
                last.* += 1;
                name = try std.fmt.allocPrint(self.arena, "{s}:{d}", .{ base, last.* });
            }
        }
        try self.known.put(self.arena, name, {});
        return name;
    }

    /// The name without the `:` and the number at its end.
    fn withoutNumber(name: []const u8) []const u8 {
        var end = name.len - 1;
        while (end > 0 and std.ascii.isDigit(name[end])) end -= 1;
        return if (name[end] == ':') name[0..end] else name;
    }
};

/// The name that a column of the result has in the `FROM` around the `SELECT`. Empty if there is nothing to make one from, as for the statement itself.
pub fn nameOf(column: *const @FieldType(Select.Column, "value")) []const u8 {
    if (column.alias) |alias| return alias;
    var inner = &column.expression;
    while (inner.* == .collate) inner = inner.collate.operand;
    return if (inner.* == .name) inner.name.column.text else column.text orelse "";
}

/// Whether the `SELECT` gives rows for groups, or one for all rows.
pub fn isGrouped(select: *const Select) bool {
    return select.group_by.len > 0 or select.having != null or callsInResult(select, isAnyAggregate);
}

fn isAnyAggregate(call: *const Written.Call) bool {
    return resolve.isAggregate(call.name.text, call.arguments.len);
}

/// Whether the result of an aggregate function depends on the order of the rows.
fn needsOrder(call: *const Written.Call) bool {
    if (!isAnyAggregate(call)) return false;
    for ([_][]const u8{ "count", "min", "max", "sum", "total", "avg" }) |name| if (eqlName(call.name.text, name)) return false;
    return true;
}

fn callsInResult(select: *const Select, comptime isWanted: fn (*const Written.Call) bool) bool {
    for (select.columns) |*column| if (column.* == .value and hasCall(&column.value.expression, isWanted)) return true;
    for (select.order_by) |*term| if (hasCall(&term.expression, isWanted)) return true;
    return if (select.having) |*having| hasCall(having, isWanted) else false;
}

/// It can be as deep as `sql_expression.max_depth`, and this calls itself, so it must not need much of the stack.
fn hasCall(expression: *const Written, comptime isWanted: fn (*const Written.Call) bool) bool {
    switch (expression.*) {
        .null, .number, .text, .blob, .name, .variable => return false,
        .collate => |*collate| return hasCall(collate.operand, isWanted),
        .unary => |*unary| return hasCall(unary.operand, isWanted),
        .binary => |*binary| return hasCall(binary.left, isWanted) or hasCall(binary.right, isWanted),
        .match => |*match| return hasCall(match.value, isWanted) or hasCall(match.pattern, isWanted) or (if (match.escape) |escape| hasCall(escape, isWanted) else false),
        .between => |*between| return hasCall(between.value, isWanted) or hasCall(between.lower, isWanted) or hasCall(between.upper, isWanted),
        .in => |*in| return hasCall(in.value, isWanted) or haveCall(in.items, isWanted),
        .case => |*case| {
            for (case.branches) |*branch| if (hasCall(&branch.when, isWanted) or hasCall(&branch.then, isWanted)) return true;
            if (case.operand) |operand| if (hasCall(operand, isWanted)) return true;
            return if (case.otherwise) |otherwise| hasCall(otherwise, isWanted) else false;
        },
        .cast => |*cast| return hasCall(cast.operand, isWanted),
        .call => |*call| return isWanted(call) or haveCall(call.arguments, isWanted),
    }
}

fn haveCall(expressions: []const Written, comptime isWanted: fn (*const Written.Call) bool) bool {
    for (expressions) |*expression| if (hasCall(expression, isWanted)) return true;
    return false;
}

/// What is asked of a `SELECT` by the one around it. Nothing for the statement itself.
pub const Demand = struct {
    /// For each column of the result, whether its value is needed. null if all of them are. One that is not is NULL, unless it decides which rows there are.
    used: ?[]const bool = null,
    /// What it is for the one around it.
    inner: ?*const Subquery = null,
    /// Whether this is about one of several combined `SELECT`s that comes after the first. Then nobody looks for the collation of a column whose value is not needed.
    is_later: bool = false,

    /// Adds the conditions from outside to `query`, which is the `SELECT` or one of several that are combined. `definitions` are those of its tables. What is new is owned by `arena`.
    pub fn addConditions(self: *const Demand, arena: Allocator, query: *resolve.Query, definitions: []const *const Definition, variables: []const Value, is_aggregated: bool) Allocator.Error!void {
        const inner = self.inner orelse return;
        if (inner.pushed.len == 0) return;
        const references = try arena.alloc(?resolve.Reference, query.columns.len);
        @memset(references, null);
        var copier: Copier = .{
            .arena = arena,
            .preparer = .{ .arena = arena, .definitions = definitions, .variables = variables },
            .query = query,
            .outside = inner.definition.columns,
            .references = references,
        };
        // Groups can be left out only after all of their rows were read.
        const clause = if (is_aggregated) &query.having else &query.where;
        for (inner.pushed) |condition| {
            const copy = try copier.node(condition);
            if (clause.*) |before| {
                const left = try arena.create(Resolved);
                left.* = before;
                clause.* = .{ .binary = .{ .operator = .@"and", .left = left, .right = copy } };
            } else clause.* = copy.*;
        }
        query.part_count += copier.part_count;
    }
};

/// Finds the conditions of `query` that can be computed inside of a `SELECT` in its `FROM`. `conditions` has all of them, but none from a `HAVING`. Each one is computed outside too. Also finds out whether it is `Subquery.is_lazy` and `Subquery.is_before_right`. `demand` is that of `query`.
pub fn pushConditions(arena: Allocator, query: *const resolve.Query, definitions: []const *const Definition, conditions: *const Conditions, is_aggregated: bool, demand: *const Demand) Allocator.Error!void {
    const is_before_right = query.tables.len == 1 and if (demand.inner) |around| around.is_before_right else false;
    for (query.tables, 0..) |*table, index| {
        const inner = table.subquery orelse continue;
        // Without an operator, it is not inlined only because it is too deep or too large.
        inner.is_lazy = inner.is_flat and (inner.select.rest.len == 0 or (!query.is_distinct and !is_aggregated));
        const has_right_after = if (conditions.last_right) |last| index < last else false;
        inner.is_before_right = inner.is_simple and inner.limit == .none and (is_before_right or has_right_after);
        if (inner.takes == .none or is_before_right) continue;
        // The rows that never matched in a `RIGHT JOIN` must not be taken from fewer rows.
        if (conditions.last_right) |last| if (index <= last) continue;
        var pushed: std.ArrayList(*const Resolved) = .empty;
        var part_count: usize = 0;
        for (conditions.list.items) |condition| {
            const is_own = if (condition.on) |on| on.is_outer and on.table == index else false;
            const is_outer = if (condition.on) |on| on.is_outer else false;
            // Those of a `LEFT JOIN` decide which rows match, and the others say nothing about that.
            if (conditions.joins[index].is_left != is_own or is_outer != is_own) continue;
            if (condition.on) |on| if (conditions.last_right) |last| if (on.table <= last) continue;
            const is_taken = switch (inner.takes) {
                .none => unreachable,
                .same_for_equal => having_conditions.isSameForEqual(condition.expression, definitions, index, inner.are_binary),
                .all => usesOnly(condition.expression, index),
            };
            if (!is_taken) continue;
            const larger = part_count + partsOf(condition.expression, inner.largest_column);
            if (larger > max_pushed_parts) continue;
            part_count = larger;
            try pushed.append(arena, condition.expression);
        }
        inner.pushed = pushed.items;
    }
}

/// How many parts the expression has if each name of a column has `parts_of_name`. It is never much more than a condition of a statement has, times that.
///
/// A tree can be deep and this calls itself, so it must not need much of the stack.
fn partsOf(expression: *const Resolved, parts_of_name: usize) usize {
    const inner = resolve.withoutAlias(expression);
    var count: usize = 1;
    switch (inner.*) {
        .null, .number, .text, .blob, .variable => {},
        .name => |*reference| count += if (reference.* == .derived) partsOf(reference.derived.expression, parts_of_name) else parts_of_name,
        .unary => |*unary| count += partsOf(unary.operand, parts_of_name),
        .binary => |*binary| count += partsOf(binary.left, parts_of_name) + partsOf(binary.right, parts_of_name),
        .match => |*match| {
            count += partsOf(match.value, parts_of_name) + partsOf(match.pattern, parts_of_name);
            if (match.escape) |escape| count += partsOf(escape, parts_of_name);
        },
        .between => |*between| count += partsOf(between.value, parts_of_name) + partsOf(between.lower, parts_of_name) + partsOf(between.upper, parts_of_name),
        .in => |*in| {
            count += partsOf(in.value, parts_of_name);
            for (in.items) |*item| count += partsOf(item, parts_of_name);
        },
        .case => |*case| {
            for (case.branches) |*branch| count += partsOf(&branch.when, parts_of_name) + partsOf(&branch.then, parts_of_name);
            if (case.operand) |operand| count += partsOf(operand, parts_of_name);
            if (case.otherwise) |otherwise| count += partsOf(otherwise, parts_of_name);
        },
        .collate => |*collate| count += partsOf(collate.operand, parts_of_name),
        .cast => |*cast| count += partsOf(cast.operand, parts_of_name),
        .call => |*call| for (call.arguments) |*argument| {
            count += partsOf(argument, parts_of_name);
        },
    }
    return count;
}

/// Whether the expression uses no other table than the one with this index.
///
/// A tree can be deep and this calls itself, so it must not need much of the stack.
fn usesOnly(expression: *const Resolved, table: usize) bool {
    const inner = resolve.withoutAlias(expression);
    switch (inner.*) {
        .null, .number, .text, .blob, .variable => return true,
        .name => |*reference| return switch (reference.*) {
            .column => |column| column.table == table,
            .boolean => true,
            .derived => |derived| derived.presence == null and usesOnly(derived.expression, table),
            .rowid, .merged => false,
            .alias => unreachable, // `inner` is what it stands for.
        },
        .unary => |*unary| return usesOnly(unary.operand, table),
        .binary => |*binary| return usesOnly(binary.left, table) and usesOnly(binary.right, table),
        .match => |*match| return usesOnly(match.value, table) and usesOnly(match.pattern, table) and (if (match.escape) |escape| usesOnly(escape, table) else true),
        .between => |*between| return usesOnly(between.value, table) and usesOnly(between.lower, table) and usesOnly(between.upper, table),
        .in => |*in| return usesOnly(in.value, table) and allUseOnly(in.items, table),
        .case => |*case| {
            for (case.branches) |*branch| if (!usesOnly(&branch.when, table) or !usesOnly(&branch.then, table)) return false;
            if (case.operand) |operand| if (!usesOnly(operand, table)) return false;
            return if (case.otherwise) |otherwise| usesOnly(otherwise, table) else true;
        },
        .collate => |*collate| return usesOnly(collate.operand, table),
        .cast => |*cast| return usesOnly(cast.operand, table),
        .call => |*call| return allUseOnly(call.arguments, table),
    }
}

fn allUseOnly(expressions: []const Resolved, table: usize) bool {
    for (expressions) |*expression| if (!usesOnly(expression, table)) return false;
    return true;
}

/// Copies conditions from outside of a `SELECT`, with what its columns stand for in the place of their names.
const Copier = struct {
    arena: Allocator,
    /// Knows the tables of `query`. Nothing is computed with what it prepares.
    preparer: evaluate.Preparer,
    query: *const resolve.Query,
    /// What the columns are outside.
    outside: []const Column,
    /// For each column of `query`, what stands for it, once that is known.
    references: []?resolve.Reference,
    /// How many parts there are in the copies, as `resolve.max_parts` counts them.
    part_count: usize = 0,

    fn referenceTo(self: *Copier, index: usize) Allocator.Error!resolve.Reference {
        const column = &self.query.columns[index];
        self.part_count += column.part_count;
        if (self.references[index]) |reference| return reference;
        const traits = try self.preparer.traitsOf(&column.expression);
        // Of combined `SELECT`s, the first one has the collation for all.
        const collation = self.outside[index].collation;
        const reference: resolve.Reference = reference: {
            if (column.expression == .name and eqlName(traits.collation orelse "BINARY", collation)) switch (column.expression.name) {
                .column, .rowid, .derived => break :reference column.expression.name,
                .merged, .boolean, .alias => {},
            };
            const derived = try self.arena.create(resolve.Reference.Derived);
            derived.* = .{ .expression = &column.expression, .affinity = traits.affinity, .collation = collation, .presence = null, .part_count = column.part_count };
            break :reference .{ .derived = derived };
        };
        self.references[index] = reference;
        return reference;
    }

    fn node(self: *Copier, expression: *const Resolved) Allocator.Error!*const Resolved {
        const copy = try self.arena.create(Resolved);
        try self.copyTo(copy, expression);
        return copy;
    }

    fn list(self: *Copier, expressions: []const Resolved) Allocator.Error![]const Resolved {
        const copies = try self.arena.alloc(Resolved, expressions.len);
        for (copies, expressions) |*copy, *expression| try self.copyTo(copy, expression);
        return copies;
    }

    /// A tree can be deep and this calls itself, so it must not need much of the stack.
    fn copyTo(self: *Copier, copy: *Resolved, expression: *const Resolved) Allocator.Error!void {
        self.part_count += 1;
        switch (expression.*) {
            .null, .number, .text, .blob, .variable => copy.* = expression.*,
            .name => |*reference| try self.copyName(copy, reference),
            .unary => |*unary| copy.* = .{ .unary = .{ .operator = unary.operator, .operand = try self.node(unary.operand) } },
            .binary => |*binary| copy.* = .{ .binary = .{ .operator = binary.operator, .left = try self.node(binary.left), .right = try self.node(binary.right) } },
            .match => |*match| copy.* = .{ .match = .{
                .operator = match.operator,
                .value = try self.node(match.value),
                .pattern = try self.node(match.pattern),
                .escape = if (match.escape) |escape| try self.node(escape) else null,
            } },
            .between => |*between| copy.* = .{ .between = .{ .value = try self.node(between.value), .lower = try self.node(between.lower), .upper = try self.node(between.upper) } },
            .in => |*in| copy.* = .{ .in = .{ .value = try self.node(in.value), .items = try self.list(in.items) } },
            .case => |*case| try self.copyCase(copy, case),
            .collate => |*collate| copy.* = .{ .collate = .{ .operand = try self.node(collate.operand), .collation = collate.collation } },
            .cast => |*cast| copy.* = .{ .cast = .{ .operand = try self.node(cast.operand), .type_name = cast.type_name } },
            .call => |*call| copy.* = .{ .call = .{ .name = call.name, .arguments = try self.list(call.arguments), .has_star = call.has_star, .is_distinct = call.is_distinct } },
        }
    }

    fn copyName(self: *Copier, copy: *Resolved, reference: *const resolve.Reference) Allocator.Error!void {
        copy.* = .{
            .name = switch (reference.*) {
                .column => |column| try self.referenceTo(column.index),
                .boolean => |value| .{ .boolean = value },
                .alias => |expression| .{ .alias = try self.node(expression) },
                .derived => |derived| derived: {
                    const inner = try self.arena.create(resolve.Reference.Derived);
                    inner.* = derived.*;
                    inner.expression = try self.node(derived.expression);
                    break :derived .{ .derived = inner };
                },
                .rowid, .merged => unreachable, // `usesOnly` does not let these through.
            },
        };
    }

    fn copyCase(self: *Copier, copy: *Resolved, case: *const Resolved.Case) Allocator.Error!void {
        const branches = try self.arena.alloc(Resolved.Case.Branch, case.branches.len);
        for (branches, case.branches) |*branch, *from| {
            try self.copyTo(&branch.when, &from.when);
            try self.copyTo(&branch.then, &from.then);
        }
        copy.* = .{ .case = .{
            .operand = if (case.operand) |operand| try self.node(operand) else null,
            .branches = branches,
            .otherwise = if (case.otherwise) |otherwise| try self.node(otherwise) else null,
        } };
    }
};

/// Gives the rows of a `Subquery` to a `scan.Scan`. After an error, only `restart` and `deinit` can be called.
pub const Run = struct {
    gpa: Allocator,
    subquery: *const Subquery,
    rows: PlanRows,
    state: State = .start,
    /// Owns the rows in `kept`.
    arena: std.heap.ArenaAllocator,
    /// Every row, if `state` is `complete`.
    kept: std.ArrayList([]const Value) = .empty,
    /// The current row, if it is in `kept`.
    position: usize = 0,

    const State = enum {
        /// No row was read.
        start,
        /// Each row is given as soon as it is found. `rows` is at the current one.
        passing,
        /// All rows are being read, and `kept` has some of them.
        filling,
        /// `kept` has all rows, and `rows` has nothing any more.
        complete,
    };

    /// Takes `rows`, which has not been started. `budget` has to stay where it is until `deinit`.
    pub fn create(gpa: Allocator, one: *const Subquery, rows: PlanRows, budget: *evaluate.Budget) Allocator.Error!*Run {
        const self = try gpa.create(Run);
        self.* = .{ .gpa = gpa, .subquery = one, .rows = rows, .arena = .init(budget.allocator()) };
        return self;
    }

    /// Frees the memory and the cursors, also the memory of `self`.
    pub fn deinit(self: *Run) void {
        self.forget();
        self.rows.deinit();
        self.gpa.destroy(self);
    }

    /// Moves to the first row. Returns false if there is none. If `is_once`, this is called only once until `restart`, and no row has to be kept here. `is_kept` tells whether
    /// something else keeps the rows that this gives.
    pub fn first(self: *Run, is_once: bool, is_kept: bool) scan.Error!bool {
        switch (self.state) {
            .start => {},
            .complete => return self.goTo(0),
            .passing, .filling => unreachable,
        }
        self.rows.setKept(is_kept or !is_once);
        self.rows.setLazy(is_once and self.subquery.is_lazy);
        if (is_once) {
            self.state = .passing;
            return try self.rows.next() != null;
        }
        self.state = .filling;
        const budget = self.rows.first.memory.budget;
        while (try self.rows.next()) |row| {
            budget.is_full = false;
            const room = try self.kept.addOne(budget.allocator());
            room.* = &.{};
            room.* = try copyRow(self.arena.allocator(), row);
        }
        self.rows.reset(.nothing);
        self.state = .complete;
        return self.goTo(0);
    }

    /// Moves to the next row. Returns false when there are no more.
    pub fn next(self: *Run) scan.Error!bool {
        return switch (self.state) {
            .passing => try self.rows.next() != null,
            .complete => self.goTo(self.position + 1),
            .start, .filling => unreachable,
        };
    }

    /// Moves to the row with this index. Returns false if there is none. Call it only if the rows are kept.
    pub fn goTo(self: *Run, index: usize) bool {
        std.debug.assert(self.state == .complete);
        self.position = index;
        return index < self.kept.items.len;
    }

    /// The value of a column of the current row. It is valid until this moves. Call it only for one of `Subquery.used`.
    pub fn value(self: *Run, column: usize) scan.Error!Value {
        return if (self.state == .complete) self.kept.items[self.position][column] else self.rows.value(column);
    }

    /// Goes back to the start and forgets all rows. From then on, no index is used if that is `avoided`.
    pub fn restart(self: *Run, avoided: scan.Scan.Avoided) void {
        // Nothing was read since the last time.
        if (self.state == .start and avoided != .indexes) return;
        self.forget();
        self.rows.reset(avoided);
        self.state = .start;
    }

    fn forget(self: *Run) void {
        self.kept.clearAndFree(self.rows.first.memory.budget.allocator());
        _ = self.arena.reset(.free_all);
        self.position = 0;
    }
};

test "subquery: every column gets a name of its own" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var names: Names = .{ .arena = arena.allocator() };
    for ([_][2][]const u8{
        .{ "a", "a" },   .{ "A", "A:1" },             .{ "a", "a:2" },          .{ "b:7", "b:7" },       .{ "b:7", "b:1" }, .{ "b", "b" },
        .{ "a:", "a:" }, .{ "a:", "a:3" },            .{ "", "column9" },       .{ "True", "column10" }, .{ "7", "7" },     .{ "7", "7:1" },
        .{ ":1", ":1" }, .{ "column14", "column14" }, .{ "false", "column15" },
        .{ "é", "é" },
    }, 0..) |case, i| {
        errdefer std.debug.print("column {d}\n", .{i});
        try testing.expectEqualStrings(case[1], try names.add(case[0], i));
    }
}

/// `t` has the rows (1, a), (2, B), (NULL, c), and (2, b), and `u` has 2, 3, and b.
const test_tables = [_]Fixture.TableSource{
    .{ .sql = "CREATE TABLE t(k, s COLLATE nocase)", .node = .{ .rows = &.{ "\x03\x09\x0fa", "\x03\x01\x0f\x02B", "\x03\x00\x0fc", "\x03\x01\x0f\x02b" } } },
    .{ .sql = "CREATE TABLE u(v)", .node = .{ .rows = &.{ "\x02\x01\x02", "\x02\x01\x03", "\x02\x0fb" } } },
};

fn readAll(gpa: Allocator, file: Storage) !void {
    const db: *Database = try .open(gpa, file, .{});
    defer db.close();
    defer testing.expectEqual(.none, WatchedLock.level) catch @panic("a lock is left");
    for ([_]struct { []const u8, []const []const u8 }{
        // Its table takes its place.
        .{ "SELECT z || 'y' FROM (SELECT s || 'x' AS z, k FROM t) WHERE k = 2", &.{ "Bxy", "bxy" } },
        // The rows pass through.
        .{ "SELECT z || '' FROM (SELECT s || 'x' AS z FROM t UNION ALL SELECT v || 'y' FROM u) WHERE z > 'b' LIMIT 3", &.{ "cx", "bx", "by" } },
        // They are kept, and found by their values.
        .{ "SELECT v || z FROM u LEFT JOIN (SELECT DISTINCT k, s || 'x' AS z FROM t) ON k = v WHERE v < 3", &.{ "2Bx", "2bx" } },
        .{ "SELECT z FROM u CROSS JOIN (SELECT max(s) || 'x' AS z FROM t)", &.{ "cx", "cx", "cx" } },
        .{ "SELECT z FROM (SELECT z FROM (SELECT s || 'x' AS z FROM t ORDER BY 1 LIMIT 3) UNION SELECT 'z' || 'z') ORDER BY z DESC", &.{ "zz", "bx", "ax", "Bx" } },
    }) |case| {
        errdefer std.debug.print("sql: {s}\n", .{case[0]});
        var rows = try db.query(case[0]);
        defer rows.deinit();
        for (case[1]) |expected| try testing.expectEqualStrings(expected, (try rows.next()).?[0].text.bytes);
        try testing.expectEqual(null, try rows.next());
    }
}

test "subquery: failed reads and running out of memory are reported without a leak or a lock" {
    var fixture: Fixture = undefined;
    try fixture.init(&test_tables);
    defer fixture.deinit();
    try readAll(testing.allocator, WatchedLock.wrap(fixture.file));
    try testing.checkAllAllocationFailures(testing.allocator, readAll, .{WatchedLock.wrap(fixture.file)});
    var counted: FaultStorage = .init(testing.allocator, .{ .n = std.math.maxInt(u64), .options = .{ .op = .read } });
    const all = try counted.wrap(try fixture.mem.open());
    defer all.close();
    try readAll(testing.allocator, WatchedLock.wrap(all));
    for (1..@intCast(counted.count + 1)) |n| {
        var fault: FaultStorage = .init(testing.allocator, .{ .n = n, .options = .{ .op = .read } });
        const file = try fault.wrap(try fixture.mem.open());
        defer file.close();
        try testing.expectError(error.InputOutput, readAll(testing.allocator, WatchedLock.wrap(file)));
    }
}

test "subquery: a statement that is stopped or runs again reads the rows anew" {
    var fixture: Fixture = undefined;
    try fixture.init(&test_tables);
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, WatchedLock.wrap(fixture.file), .{});
    defer db.close();
    const statement = try db.prepare("SELECT x.k, y.z FROM (SELECT k FROM t WHERE k >= ?1 LIMIT 9) x JOIN (SELECT v AS z FROM u UNION SELECT ?2) y ON y.z = x.k");
    defer statement.deinit();
    for ([_]struct { [2]i64, usize }{ .{ .{ 1, 1 }, 3 }, .{ .{ 2, 9 }, 2 }, .{ .{ 3, 1 }, 0 }, .{ .{ 1, 9 }, 2 }, .{ .{ 1, 1 }, 3 } }) |case| {
        for (case[0], 1..) |value, number| try statement.bind(number, .{ .integer = value });
        for (0..case[1] + 1) |stop_after| {
            var rows = try statement.query();
            defer rows.deinit();
            for (0..stop_after) |_| try testing.expect(try rows.next() != null);
            try testing.expectEqual(.shared, WatchedLock.level);
            if (stop_after == case[1]) try testing.expectEqual(null, try rows.next());
        }
        try testing.expectEqual(.none, WatchedLock.level);
    }
}
