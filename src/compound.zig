//! Combines the rows of several `SELECT`s with `UNION ALL`, `UNION`, `INTERSECT`, and `EXCEPT`, with the answers of sqlite3 3.55.
//!
//! `query.zig` gives the rows of each `SELECT`, as if it was a statement of its own. The operators count from left to right, and all of them are the
//! same strong, so `a UNION ALL b INTERSECT c` leaves only rows of `c`. The `ORDER BY` and the `LIMIT` are about all rows together.
//!
//! There are three ways to do this:
//!
//! * With only `UNION ALL` and no `ORDER BY`, the `SELECT`s run one after the other. Each row is given as soon as it is found, and nothing is kept. What the `LIMIT` does
//!   not let through is not computed, and neither are the columns of what the `OFFSET` skips. With a `UNION` too, this is enough if a 1 is written after the `LIMIT`,
//!   because the first row is there only once. As in sqlite3, this is done only if no `UNION ALL` comes after a `UNION`, and without an `OFFSET`.
//! * With only `UNION ALL` and an `ORDER BY`, all rows are found and sorted before the first one is given. With a `LIMIT`, each `SELECT` sorts its own rows first and gives
//!   only the ones that could be let through. So as in sqlite3, the columns of its other rows are not computed.
//! * With any other operator, all rows are found too. Up to the last of these operators, only the different rows are kept, because that one leaves no row twice. The right side of an
//!   `INTERSECT` or `EXCEPT` is not kept, and it does not run at all if nothing is left on the left side. Without an `ORDER BY`, the rows come in the order of their columns, and the columns that an
//!   `ORDER BY` does not have count after its terms. sqlite3 promises neither, but this is what it does.
//!
//! Two rows are the same if all their values are, as for a `DISTINCT`. A value is not converted to the type of a column on another side before that, so 5 and `'5'` differ. For each column of the result, one collation
//! counts in the whole statement: that of the first `SELECT`, from the left, whose column has one. A column of a table always has one, but a constant and the rowid do not. Of several rows that are the same, sqlite3
//! promises nothing about which one it gives. A `COLLATE` in the `ORDER BY` does not change which rows are the same.
//!
//! If there is an operator other than `UNION ALL`, and a `COLLATE` in the `ORDER BY`, sqlite3 sorts the rows in a statement around this one. There, each column of the result has a type like that of a
//! table. If that is `REAL`, its integers become real numbers before they are sorted, and 5 is given as 5.0. `ColumnType` tells when that is so.
//!
//! What is kept counts for `Database.Options.max_held`, together with what the current `SELECT` holds, and if there is no room the statement is refused with `error.TooBig`. The
//! rows that are read add to that limit as in `query.zig`. Those that an index leaves out do not, so if there is no room with one, everything starts again without any.
//!
//! If a `SELECT` finds the rows of its table in the order of an index, sqlite3 can stop as soon as it has found the end of the other side. Then it does not notice what would be refused in
//! the rest of these rows. Here all of them are read.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Affinity = @import("create_table.zig").Affinity;
const Collation = @import("compare.zig").Collation;
const copyRow = @import("distinct.zig").copyRow;
const Database = @import("database.zig").Database;
const Definition = @import("create_table.zig").Definition;
const Entry = @import("schema.zig").Entry;
const evaluate = @import("evaluate.zig");
const FaultStorage = @import("fault_storage.zig").FaultStorage;
const Fixture = @import("database_fixture.zig").Fixture;
const Plan = @import("query.zig").Plan;
const PlanError = @import("query.zig").PlanError;
const resolve = @import("resolve.zig");
const RowContext = @import("distinct.zig").Context;
const Rows = @import("query.zig").Rows;
const Select = @import("sql_select.zig").Select;
const SelectRows = @import("query.zig").SelectRows;
const scan = @import("scan.zig");
const sort = @import("sort.zig");
const subquery = @import("subquery.zig");
const Storage = @import("storage.zig").Storage;
const Value = @import("record.zig").Value;
const WatchedLock = @import("query.zig").WatchedLock;
const Written = @import("sql_expression.zig").Expression;
const testing = std.testing;

/// What comes after the first `SELECT` of a statement, and what is done with the rows of all of them. Like a `Plan`, it does not change.
pub const Combination = struct {
    /// Owns everything here but the plans.
    arena: std.heap.ArenaAllocator,
    /// The `SELECT`s after the first one. There is at least one.
    parts: []Part,
    way: Way,
    /// The index of the column that each term of the order is about. Empty for `Way.one_by_one`.
    keys: []const usize,
    /// How to compare each of `keys`.
    terms: []const sort.Term,
    /// The columns that are not one of `keys`. They come after these in the rows that are sorted.
    others: []const usize,
    /// For each column, where it is in a row that is sorted.
    places: []const usize,
    /// How to compare each column to find the rows that are the same. Empty if the way is not `Way.distinct`.
    collations: []const Collation,
    /// For each column, whether its integers become real numbers after the rows are combined. Empty if that is so for none.
    becomes_real: []const bool,
    limit: ?Plan.Limit,

    /// One `SELECT` and what comes before it.
    pub const Part = struct {
        operator: Select.Operator,
        plan: Plan,
    };

    const Way = enum {
        /// The rows are given as they are found.
        one_by_one,
        /// All rows are sorted.
        sorted,
        /// The rows that are the same are found, and the rest is sorted.
        distinct,

        fn of(arena: Allocator, select: *const Select) Allocator.Error!Way {
            const has_only_all = for (select.rest) |*operand| {
                if (operand.operator != .union_all) break false;
            } else true;
            if (select.order_by.len > 0) return if (has_only_all) .sorted else .distinct;
            return if (has_only_all or try isFirstRowEnough(arena, select)) .one_by_one else .distinct;
        }

        /// Whether sqlite3 takes each `UNION` for a `UNION ALL`, because the statement gives only the first row.
        fn isFirstRowEnough(arena: Allocator, select: *const Select) Allocator.Error!bool {
            const limit = if (select.limit) |*limit| limit else return false;
            if (limit.offset != null or try resolve.wholeNumber(arena, &limit.count) != 1) return false;
            var has_union = false;
            for (select.rest) |*operand| switch (operand.operator) {
                .union_all => if (has_union) return false,
                .@"union" => has_union = true,
                .intersect, .except => return false,
            };
            return true;
        }
    };

    /// Makes the plan for a statement that combines several `SELECT`s. The arguments and the result are as for `Plan.initInner`.
    pub fn plan(gpa: Allocator, select: *const Select, scope: resolve.Scope, variables: []const Value, demand: subquery.Demand) PlanError!Plan {
        const self = try gpa.create(Combination);
        errdefer gpa.destroy(self);
        self.arena = .init(gpa);
        errdefer self.arena.deinit();
        const arena = self.arena.allocator();
        if (select.order_by.len > resolve.max_columns) return error.TooManyColumns;

        const selects = try separate(arena, select);
        const found_columns = try arena.alloc(?usize, select.order_by.len);
        const columns = try lookUp(gpa, arena, selects, scope, variables, select.order_by, found_columns);

        self.way = try .of(arena, select);
        try self.chooseOrder(arena, select.order_by, found_columns, columns);
        self.becomes_real = &.{};
        const has_collation = for (select.order_by) |*term| {
            if (hasCollation(&term.expression)) break true;
        } else false;
        if (self.way == .distinct and has_collation) {
            const becomes_real = try arena.alloc(bool, columns.len);
            for (becomes_real, columns) |*is_real, *column| is_real.* = column.type.affinityOfAll() == .real;
            self.becomes_real = becomes_real;
        }
        self.limit = if (select.limit) |*limit| limit: {
            const resolved = try arena.create(resolve.Query.Limit);
            resolved.* = try resolve.resolveLimit(arena, limit);
            var preparer: evaluate.Preparer = .{ .arena = arena, .variables = variables };
            break :limit try .init(&preparer, resolved);
        } else null;
        if (self.way == .sorted and self.limit != null) {
            const order = try self.ownOrder(arena);
            for (selects) |*one| one.order_by = order;
        }

        // A column decides which rows there are, or their order, in all `SELECT`s or in none.
        const needed: ?[]const bool = if (demand.used) |flags| needed: {
            const has_only_all = for (select.rest) |*operand| {
                if (operand.operator != .union_all) break false;
            } else true;
            const has_plain = for (selects) |*one| {
                if (one.is_distinct or subquery.isGrouped(one)) break false;
            } else true;
            if (!has_only_all or !has_plain) break :needed null;
            const needed = try arena.dupe(bool, flags);
            for (found_columns) |column| needed[column.?] = true;
            break :needed needed;
        } else null;
        var scope_of_each = scope;
        scope_of_each.is_combined = true;
        var first: Plan = try .initAlone(gpa, &selects[0], scope_of_each, variables, .{ .used = needed, .inner = demand.inner });
        errdefer first.deinit();
        self.parts = try arena.alloc(Part, select.rest.len);
        var count: usize = 0;
        errdefer for (self.parts[0..count]) |*part| part.plan.deinit();
        var part_count = first.part_count;
        for (self.parts, selects[1..], select.rest) |*part, *one, *operand| {
            part.* = .{ .operator = operand.operator, .plan = try .initAlone(gpa, one, scope_of_each, variables, .{ .used = needed, .inner = demand.inner, .is_later = true }) };
            count += 1;
            part_count += part.plan.part_count;
        }
        first.combination = self;
        first.part_count = part_count;
        return first;
    }

    /// Returns what is known of each column of the result, and finds mistakes in the names. The result is owned by `arena`.
    pub fn describe(gpa: Allocator, arena: Allocator, select: *const Select, scope: resolve.Scope, variables: []const Value) PlanError![]const Column {
        if (select.order_by.len > resolve.max_columns) return error.TooManyColumns;
        const found_columns = try arena.alloc(?usize, select.order_by.len);
        return lookUp(gpa, arena, try separate(arena, select), scope, variables, select.order_by, found_columns);
    }

    /// Each `SELECT` as if it stood alone.
    fn separate(arena: Allocator, select: *const Select) Allocator.Error![]Select {
        const selects = try arena.alloc(Select, 1 + select.rest.len);
        selects[0] = select.*;
        selects[0].rest = &.{};
        selects[0].order_by = &.{};
        selects[0].limit = null;
        for (selects[1..], select.rest) |*one, *operand| one.* = operand.select;
        return selects;
    }

    /// Frees all memory, also that of `self`.
    pub fn deinit(self: *Combination) void {
        const gpa = self.arena.child_allocator;
        for (self.parts) |*part| part.plan.deinit();
        self.arena.deinit();
        gpa.destroy(self);
    }

    /// Whether the rows of a `SELECT` are kept after the next one is found.
    pub fn keepsRows(self: *const Combination) bool {
        return self.way != .one_by_one;
    }

    /// What is known of a column of the result from all `SELECT`s together.
    pub const Column = struct {
        /// The name of its collation. null if it has none in any of them.
        collation: ?[]const u8 = null,
        /// The same for the first one alone.
        first_collation: ?[]const u8 = null,
        /// Whether any of them has one other than `BINARY`.
        has_other_collation: bool = false,
        /// Whether they do not all have the same affinity.
        has_other_affinity: bool = false,
        first_affinity: ?Affinity = null,
        /// How many parts the largest one has, as `resolve.max_parts` counts them.
        part_count: usize = 0,
        /// `resolve.Query.Column.outer_name` of the first one.
        name: []const u8,
        type: ColumnType = .{},

        /// Adds the column of the next `SELECT`, which `preparer` can prepare.
        pub fn add(self: *Column, preparer: *evaluate.Preparer, of_select: *const resolve.Query.Column) Allocator.Error!void {
            const column = &of_select.expression;
            self.part_count = @max(self.part_count, of_select.part_count);
            const traits = try preparer.traitsOf(column);
            self.collation = self.collation orelse traits.collation;
            if (self.type.count == 0) {
                self.first_collation = traits.collation;
                self.first_affinity = traits.affinity;
            } else if (traits.affinity != self.first_affinity) self.has_other_affinity = true;
            if (traits.collation) |name| self.has_other_collation = self.has_other_collation or !std.ascii.eqlIgnoreCase(name, "binary");
            try self.type.add(preparer, column, traits.affinity);
        }
    };

    /// Finds the column for each term of `order_by`. Returns what is known of each column of the result.
    fn lookUp(
        gpa: Allocator,
        arena: Allocator,
        selects: []const Select,
        scope: resolve.Scope,
        variables: []const Value,
        order_by: []const Select.OrderTerm,
        found_columns: []?usize,
    ) PlanError![]const Column {
        @memset(found_columns, null);
        var combination: resolve.Combination = .{ .order_by = order_by, .columns = found_columns };
        var columns: []Column = &.{};
        // The plans look up the names once more. Until then, this is not kept for all of them.
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        for (selects, 0..) |*select, i| {
            _ = scratch.reset(.retain_capacity);
            const query = try combination.resolve(scratch.allocator(), select, scope);
            if (i == 0) {
                columns = try arena.alloc(Column, query.columns.len);
                for (columns, query.columns) |*column, *of_select| column.* = .{ .name = of_select.outer_name };
            }
            const definitions = try scratch.allocator().alloc(*const Definition, query.tables.len);
            for (definitions, query.tables) |*definition, *table| definition.* = table.definition;
            var preparer: evaluate.Preparer = .{ .arena = scratch.allocator(), .definitions = definitions, .variables = variables };
            for (columns, query.columns) |*column, *of_select| {
                try column.add(&preparer, of_select);
            }
        }
        try combination.finish();
        return columns;
    }

    /// Sets everything that is about the order and about rows that are the same.
    fn chooseOrder(self: *Combination, arena: Allocator, order_by: []const Select.OrderTerm, found_columns: []const ?usize, columns: []const Column) PlanError!void {
        self.collations = &.{};
        self.keys = &.{};
        self.terms = &.{};
        self.others = &.{};
        self.places = &.{};
        // As in sqlite3, a collation that is not needed can be one that does not exist.
        if (self.way == .one_by_one) return;
        if (self.way == .distinct) {
            const collations = try arena.alloc(Collation, columns.len);
            for (collations, columns) |*collation, *column| collation.* = try .parse(column.collation orelse "binary");
            self.collations = collations;
        }
        var keys: std.ArrayList(usize) = .empty;
        var terms: std.ArrayList(sort.Term) = .empty;
        // With the same column and collation, a later term changes nothing, and a short text can have many of these.
        const seen = try arena.alloc(std.EnumSet(Collation), columns.len);
        @memset(seen, .empty);
        for (order_by, found_columns) |*written, found| {
            const column = found.?;
            const collation: Collation = try .parse(if (written.expression == .collate) written.expression.collate.collation else columns[column].collation orelse "binary");
            if (seen[column].contains(collation)) continue;
            seen[column].insert(collation);
            try keys.append(arena, column);
            try terms.append(arena, .{ .collation = collation, .is_descending = written.is_descending, .nulls = written.nulls });
        }
        if (self.way == .distinct) for (self.collations, seen, 0..) |collation, *of_column, column| {
            if (of_column.contains(collation)) continue;
            of_column.insert(collation);
            try keys.append(arena, column);
            try terms.append(arena, .{ .collation = collation });
        };

        const places = try arena.alloc(usize, columns.len);
        var others: std.ArrayList(usize) = .empty;
        for (seen, places, 0..) |*of_column, *place, column| {
            if (of_column.count() > 0) continue;
            place.* = keys.items.len + others.items.len;
            try others.append(arena, column);
        }
        for (keys.items, 0..) |column, place| places[column] = place;
        self.keys = keys.items;
        self.terms = terms.items;
        self.others = others.items;
        self.places = places;
    }

    /// The `ORDER BY` of the whole statement, as it is written for one `SELECT` alone.
    fn ownOrder(self: *const Combination, arena: Allocator) Allocator.Error![]const Select.OrderTerm {
        const order = try arena.alloc(Select.OrderTerm, self.keys.len);
        for (order, self.keys, self.terms) |*written, column, *term| {
            const number = try arena.create(@FieldType(Select.OrderTerm, "expression"));
            number.* = .{ .number = try std.fmt.allocPrint(arena, "{d}", .{column + 1}) };
            written.* = .{
                .expression = .{ .collate = .{ .operand = number, .collation = @tagName(term.collation) } },
                .is_descending = term.is_descending,
                .nulls = term.nulls,
            };
        }
        return order;
    }

    /// The number of `SELECT`s up to the last operator other than `UNION ALL`. What comes before that one has no row twice in the end.
    fn distinctCount(self: *const Combination) usize {
        var count = self.parts.len;
        while (count > 0 and self.parts[count - 1].operator == .union_all) count -= 1;
        return 1 + count;
    }
};

/// Whether there is a `COLLATE` anywhere in the expression. It can be as deep as `sql_expression.max_depth`.
fn hasCollation(expression: *const Written) bool {
    switch (expression.*) {
        .null, .number, .text, .blob, .name, .variable => return false,
        .collate => return true,
        .unary => |*unary| return hasCollation(unary.operand),
        .binary => |*binary| return hasCollation(binary.left) or hasCollation(binary.right),
        .match => |*match| return hasCollation(match.value) or hasCollation(match.pattern) or (if (match.escape) |escape| hasCollation(escape) else false),
        .between => |*between| return hasCollation(between.value) or hasCollation(between.lower) or hasCollation(between.upper),
        .in => |*in| return hasCollation(in.value) or haveCollation(in.items),
        .case => |*case| {
            for (case.branches) |*branch| if (hasCollation(&branch.when) or hasCollation(&branch.then)) return true;
            if (case.operand) |operand| if (hasCollation(operand)) return true;
            return if (case.otherwise) |otherwise| hasCollation(otherwise) else false;
        },
        .cast => |*cast| return hasCollation(cast.operand),
        .call => |*call| return haveCollation(call.arguments),
    }
}

fn haveCollation(expressions: []const Written) bool {
    for (expressions) |*expression| if (hasCollation(expression)) return true;
    return false;
}

/// Finds out which affinity sqlite3 gives a column of the result, as it does for the column of a `SELECT` in a `FROM`.
///
/// The affinity is that of the first `SELECT` whose column has one. But if another `SELECT` can have a value of a kind that does not go with it, which is a text for a number, or a number for a `TEXT`, it is `blob`. If the
/// column of the first `SELECT` is a `CAST`, one for numbers changes no value, so it is never `real`.
pub const ColumnType = struct {
    affinity: ?Affinity = null,
    /// What the values of the `SELECT`s can be, but for the one that `affinity` is from.
    others: evaluate.Kinds = .{},
    starts_with_cast: bool = false,
    /// How many `SELECT`s there are.
    count: usize = 0,

    /// Adds the column of the next `SELECT`. `affinity` is its own.
    fn add(self: *ColumnType, preparer: *evaluate.Preparer, column: *const resolve.Expression, affinity: ?Affinity) Allocator.Error!void {
        if (self.count == 0) self.starts_with_cast = column.* == .cast;
        self.count += 1;
        if (self.affinity == null and affinity != null) {
            self.affinity = affinity;
            return;
        }
        self.others.include(try preparer.kindsOf(column));
    }

    /// Returns null if there is none.
    pub fn affinityOfAll(self: *const ColumnType) ?Affinity {
        const affinity = self.affinity orelse return null;
        if (self.count == 1) return affinity;
        return switch (affinity) {
            .blob => .blob,
            .text => if (self.others.number) .blob else .text,
            .integer, .real, .numeric => if (self.others.text) .blob else if (self.starts_with_cast) .numeric else affinity,
        };
    }
};

/// Runs the `SELECT`s of a statement and combines their rows. `Rows` has the first one, and this has the others.
pub const Run = struct {
    gpa: Allocator,
    plan: *const Combination,
    /// One for each of `Combination.parts`.
    parts: std.ArrayList(SelectRows),
    /// Everything that is kept here. Each of the `SELECT`s knows it, so that it does not take this for its own.
    kept: evaluate.Share,
    /// Holds all rows if they are sorted.
    sorter: ?sort.Sorter = null,
    /// Room for the values of a row, in the order in which `sorter` has them or gives them.
    row: []Value,
    state: State = .start,
    /// Which rows are still to be given. What was skipped or given already does not count.
    window: Plan.Window = .{},
    /// The index of the `SELECT` that runs now. No other one holds anything.
    current: usize = 0,
    /// `Budget.max` before the first row was read.
    first_max: usize,
    /// The same as `SelectRows.is_inner`.
    is_inner: bool,

    const State = union(enum) {
        start,
        rows,
        failed: Rows.Error,
    };

    /// Makes one without any `SELECT`s. Call `addPart` for each of `Combination.parts`, and then `join`. `budget` has to stay where it is until `deinit`.
    pub fn create(gpa: Allocator, plan: *const Combination, budget: *evaluate.Budget, is_inner: bool) Allocator.Error!*Run {
        const self = try gpa.create(Run);
        errdefer gpa.destroy(self);
        const row = try gpa.alloc(Value, @max(plan.keys.len + plan.others.len, plan.places.len));
        errdefer gpa.free(row);
        self.* = .{ .gpa = gpa, .plan = plan, .parts = try .initCapacity(gpa, plan.parts.len), .kept = .{ .budget = budget }, .row = row, .first_max = budget.max, .is_inner = is_inner };
        return self;
    }

    /// Takes the next one, which has not been started.
    pub fn addPart(self: *Run, part: SelectRows) void {
        self.parts.appendAssumeCapacity(part);
        self.join(&self.parts.items[self.parts.items.len - 1]);
    }

    /// Tells `part` what else is kept beside it. The first `SELECT` needs this too.
    pub fn join(self: *const Run, part: *SelectRows) void {
        part.outside = &self.kept;
    }

    /// Frees all memory, also that of `self`, and the cursors. Call it before `first` is freed.
    pub fn deinit(self: *Run) void {
        const gpa = self.gpa;
        if (self.sorter) |*sorter| sorter.deinit();
        for (self.parts.items) |*part| part.deinit();
        self.parts.deinit(gpa);
        gpa.free(self.row);
        gpa.destroy(self);
    }

    /// Goes back to the start, like `PlanRows.reset`. Call it before that of `first`.
    pub fn reset(self: *Run, avoided: scan.Scan.Avoided) void {
        if (self.sorter) |*sorter| sorter.deinit();
        self.sorter = null;
        for (self.parts.items) |*part| part.reset(avoided);
        self.state = .start;
        self.window = .{};
        self.current = 0;
    }

    /// The `SELECT` that the current row is from, if the rows are given as they are found.
    pub fn currentPart(self: *Run, first: *SelectRows) *SelectRows {
        return self.partAt(first, self.current);
    }

    /// Like `Rows.next`. `first` is always the same one. The values are valid until this or `deinit` is called.
    pub fn next(self: *Run, first: *SelectRows) Rows.Error!?[]const Value {
        return self.find(first) catch |err| {
            const reason = self.kept.budget.explain(err);
            self.state = .{ .failed = reason };
            return reason;
        };
    }

    fn find(self: *Run, first: *SelectRows) Rows.Error!?[]const Value {
        switch (self.state) {
            .start => {
                self.kept.budget.is_full = false;
                self.first_max = self.kept.budget.max;
                // As for one `SELECT`, nothing else is computed if the limit is 0.
                if (self.plan.limit) |*limit| {
                    var memory: evaluate.Memory = .init(self.kept.budget);
                    defer memory.deinit();
                    self.window = try limit.window(&memory);
                }
                if (self.window.remaining != 0) {
                    if (self.plan.way == .one_by_one) first.begin(self.window) else self.sortAll(first) catch |err| try self.sortAgain(first, self.kept.budget.explain(err));
                }
                self.state = .rows;
            },
            .rows => {},
            .failed => |err| return err,
        }
        if (self.window.remaining == 0) return null;
        const row = (if (self.sorter) |*sorter| self.sortedRow(sorter) else try self.nextOne(first)) orelse return null;
        if (self.window.remaining) |*remaining| remaining.* -= 1;
        return row;
    }

    /// The `SELECT` with this index, counting from the left.
    fn partAt(self: *Run, first: *SelectRows, index: usize) *SelectRows {
        return if (index == 0) first else &self.parts.items[index - 1];
    }

    fn nextOne(self: *Run, first: *SelectRows) Rows.Error!?[]const Value {
        while (self.current <= self.parts.items.len) {
            const part = self.partAt(first, self.current);
            if (try part.next()) |row| return row;
            // It knows how many rows it skipped, also if it had to start again in between.
            self.window.to_skip = part.to_skip;
            part.finish();
            self.current += 1;
            if (self.current <= self.parts.items.len) self.partAt(first, self.current).begin(self.window);
        }
        return null;
    }

    fn sortedRow(self: *Run, sorter: *sort.Sorter) ?[]const Value {
        const stored = sorter.nextWhole() orelse return null;
        const row = self.row[0..self.plan.places.len];
        for (row, self.plan.places) |*value, place| value.* = stored[place];
        return row;
    }

    /// Called if `sortAll` failed for `reason`. An index can be why there was no room, because the rows that it leaves out do not add to what the statement can hold. And a `SELECT` that starts again
    /// on its own does not get back what is kept of the rows that it gave already. So this starts again with all of them, if that can help.
    fn sortAgain(self: *Run, first: *SelectRows, reason: Rows.Error) Rows.Error!void {
        if (reason != error.TooBig or self.is_inner) return reason;
        for (0..1 + self.parts.items.len) |index| {
            if (self.partAt(first, index).canBePlainer()) break;
        } else return reason;
        self.sorter.?.deinit();
        self.sorter = null;
        self.partAt(first, self.current).finish();
        for (0..1 + self.parts.items.len) |index| self.partAt(first, index).startPlainly();
        self.kept.budget.max = self.first_max;
        return self.sortAll(first);
    }

    /// Leaves all rows that are to be given in `sorter`.
    fn sortAll(self: *Run, first: *SelectRows) Rows.Error!void {
        const gpa = self.kept.allocator();
        // More rows than a `usize` can count are never held.
        const limit = if (self.window.end()) |count| std.math.cast(usize, count) else null;
        self.sorter = .init(gpa, self.plan.terms, limit);
        const sorter = &self.sorter.?;
        var done: usize = 0;
        if (self.plan.way == .distinct) {
            var set: RowSet = .init(gpa, self.plan.collations);
            defer set.deinit();
            done = self.plan.distinctCount();
            for (0..done) |index| {
                self.current = index;
                try self.combine(&set, if (index == 0) .@"union" else self.plan.parts[index - 1].operator, self.partAt(first, index));
            }
            for (set.rows.keys()) |row| try self.addSorted(sorter, row);
        }
        for (done..1 + self.parts.items.len) |index| {
            self.current = index;
            const part = self.partAt(first, index);
            // If there are only `UNION ALL`s, each `SELECT` has the same order.
            part.begin(if (self.plan.way == .sorted) .{ .remaining = self.window.end() } else .{});
            while (try part.next()) |row| try self.addSorted(sorter, row);
            part.finish();
        }
        sorter.finish();
        while (self.window.to_skip > 0) : (self.window.to_skip -= 1) if (sorter.nextWhole() == null) break;
    }

    /// Combines what is in `set` with the rows of `part`.
    fn combine(self: *Run, set: *RowSet, operator: Select.Operator, part: *SelectRows) Rows.Error!void {
        const needs_left = operator == .intersect or operator == .except;
        // As in sqlite3, the right side is not computed then, so nothing in it can be refused.
        if (needs_left and set.rows.count() == 0) return;
        part.begin(.{});
        while (try part.next()) |row| {
            self.kept.budget.is_full = false;
            switch (operator) {
                .union_all, .@"union" => try set.add(row),
                .intersect => set.mark(row),
                .except => set.remove(row),
            }
        }
        if (operator == .intersect) set.keepMarked();
        part.finish();
    }

    fn addSorted(self: *Run, sorter: *sort.Sorter, columns: []const Value) Allocator.Error!void {
        self.kept.budget.is_full = false;
        const keys = self.row[0..self.plan.keys.len];
        for (keys, self.plan.keys) |*value, column| value.* = self.toSorted(columns, column);
        if (!sorter.accepts(keys)) return;
        const others = self.row[keys.len..][0..self.plan.others.len];
        for (others, self.plan.others) |*value, column| value.* = self.toSorted(columns, column);
        try sorter.add(keys, others);
    }

    /// The value of a column as it is sorted and given.
    fn toSorted(self: *const Run, columns: []const Value, column: usize) Value {
        const value = columns[column];
        const becomes_real = self.plan.becomes_real.len > 0 and self.plan.becomes_real[column];
        return if (becomes_real and value == .integer) .{ .real = @floatFromInt(value.integer) } else value;
    }
};

/// Different rows. A copy of each of them is in memory.
const RowSet = struct {
    gpa: Allocator,
    /// Owns the copies.
    arena: std.heap.ArenaAllocator,
    /// The value tells whether `mark` was called for the row since the last `keepMarked`.
    rows: Map = .empty,
    context: Context,

    const Map = std.ArrayHashMapUnmanaged([]const Value, bool, Context, true);

    const Context = struct {
        inner: RowContext,

        pub fn hash(self: Context, row: []const Value) u32 {
            return @truncate(self.inner.hash(row));
        }

        pub fn eql(self: Context, a: []const Value, b: []const Value, _: usize) bool {
            return self.inner.eql(a, b);
        }
    };

    /// `collations` has one item for each value of a row, and must stay valid until `deinit`.
    fn init(gpa: Allocator, collations: []const Collation) RowSet {
        return .{ .gpa = gpa, .arena = .init(gpa), .context = .{ .inner = .{ .collations = collations } } };
    }

    fn deinit(self: *RowSet) void {
        self.rows.deinit(self.gpa);
        self.arena.deinit();
        self.* = undefined;
    }

    /// Copies `row`, unless the same one is there already. After an error, only `deinit` can be called.
    fn add(self: *RowSet, row: []const Value) Allocator.Error!void {
        const entry = try self.rows.getOrPutContext(self.gpa, row, self.context);
        if (entry.found_existing) return;
        entry.value_ptr.* = false;
        entry.key_ptr.* = try copyRow(self.arena.allocator(), row);
    }

    /// Removes the row that is the same as `row`, if there is one.
    fn remove(self: *RowSet, row: []const Value) void {
        _ = self.rows.swapRemoveContext(row, self.context);
    }

    fn mark(self: *RowSet, row: []const Value) void {
        if (self.rows.getPtrContext(row, self.context)) |is_marked| is_marked.* = true;
    }

    /// Removes the rows without a mark, and takes the marks from the others.
    fn keepMarked(self: *RowSet) void {
        var index = self.rows.count();
        // From the end, because the last row takes the place of the one that is removed.
        while (index > 0) {
            index -= 1;
            const is_marked = &self.rows.values()[index];
            if (is_marked.*) is_marked.* = false else self.rows.swapRemoveAtContext(index, self.context);
        }
    }
};

/// Runs `sql`, and writes its rows with a `/` after each and a `|` between their values. What the statement is refused for comes at the end.
fn writeAnswer(out: *std.Io.Writer, db: *Database, sql: []const u8) !void {
    var rows = db.query(sql) catch |err| return out.print("{t}", .{err});
    defer rows.deinit();
    return writeRows(out, &rows);
}

fn writeRows(out: *std.Io.Writer, rows: *Rows) !void {
    while (rows.next()) |found| {
        for (found orelse return, 0..) |value, i| {
            if (i > 0) try out.writeByte('|');
            switch (value) {
                .null => try out.writeAll("NULL"),
                .integer => |integer| try out.print("{d}", .{integer}),
                .real => |real| try out.print("{d:.1}", .{real}),
                .text => |text| try out.writeAll(text.bytes),
                .blob => |bytes| try out.print("x'{X}'", .{bytes}),
            }
        }
        try out.writeByte('/');
    } else |err| {
        try out.print("{t}", .{err});
        // It stays the reason.
        try testing.expectError(err, rows.next());
    }
}

/// Each case is the expected text of `writeAnswer`, and the statement.
fn expectAnswers(db: *Database, cases: []const [2][]const u8) !void {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    for (cases) |case| {
        errdefer std.debug.print("sql: {s}\n", .{case[1]});
        out.clearRetainingCapacity();
        try writeAnswer(&out.writer, db, case[1]);
        try testing.expectEqualStrings(case[0], out.written());
    }
}

/// `t` has the rows (1, a), (2, B), (NULL, c), and (2, b), and `u` has 2, 3, and b.
const test_tables = [_]Fixture.TableSource{
    .{ .sql = "CREATE TABLE t(k, s COLLATE nocase)", .node = .{ .rows = &.{ "\x03\x09\x0fa", "\x03\x01\x0f\x02B", "\x03\x00\x0fc", "\x03\x01\x0f\x02b" } } },
    .{ .sql = "CREATE TABLE u(v)", .node = .{ .rows = &.{ "\x02\x01\x02", "\x02\x01\x03", "\x02\x0fb" } } },
};

/// Is refused when it is computed.
const failing = "abs(-9223372036854775808)";

test "compound: the operators count from left to right" {
    var fixture: Fixture = undefined;
    try fixture.init(&test_tables);
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    try expectAnswers(db, &.{
        .{ "1/2/NULL/2/2/3/b/", "SELECT k FROM t UNION ALL SELECT v FROM u" },
        .{ "NULL/1/2/3/b/", "SELECT k FROM t UNION SELECT v FROM u" },
        .{ "2/", "SELECT k FROM t INTERSECT SELECT v FROM u" },
        .{ "NULL/1/", "SELECT k FROM t EXCEPT SELECT v FROM u" },
        .{ "2/", "SELECT 1 UNION ALL SELECT 2 INTERSECT SELECT 2" },
        .{ "1/1/", "SELECT 1 UNION SELECT 1 UNION ALL SELECT 1" },
        .{ "1/2/", "SELECT 1 UNION ALL SELECT 1 EXCEPT SELECT 3 UNION SELECT 2" },
        // Each `INTERSECT` and `EXCEPT` looks only at its own right side.
        .{ "3/", "SELECT 1 UNION SELECT 2 UNION SELECT 3 INTERSECT SELECT v FROM u INTERSECT SELECT 3" },
        .{ "1/", "SELECT 1 UNION SELECT 2 INTERSECT SELECT 1 EXCEPT SELECT 2 UNION SELECT 1" },
        .{ "2/", "SELECT 2 EXCEPT SELECT 2 UNION SELECT 2" },
        .{ "NULL/5/5/x'35'/", "SELECT '5' UNION SELECT 5 UNION SELECT x'35' UNION SELECT NULL UNION SELECT NULL" },
        .{ "1|2/2|1/", "SELECT 2, 1 UNION SELECT 1, 2 UNION SELECT 2, 1.0" },
    });
}

test "compound: for each column, the first SELECT with a collation decides which rows are the same" {
    var fixture: Fixture = undefined;
    try fixture.init(&test_tables);
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    try expectAnswers(db, &.{
        .{ "a/B/c/", "SELECT s FROM t UNION SELECT 'A'" },
        .{ "A/B/c/", "SELECT 'A' UNION SELECT s FROM t" },
        // A column without a written collation has `BINARY`.
        .{ "2/3/A/B/a/b/c/", "SELECT v FROM u UNION SELECT s FROM t UNION SELECT 'A'" },
        // It also counts before the `SELECT` that has it.
        .{ "x/y/", "SELECT 'x' UNION SELECT 'X' UNION ALL SELECT 'y' COLLATE nocase" },
        // The rowid has none.
        .{ "1/2/3/a/", "SELECT rowid FROM u UNION SELECT 'a' COLLATE nocase UNION SELECT 'A'" },
        // That of the `ORDER BY` is only for the order.
        .{ "A/a/", "SELECT 'a' UNION SELECT 'A' ORDER BY 1 COLLATE nocase, 1" },
        .{ "a/", "SELECT 'a' UNION SELECT 'A' COLLATE nocase ORDER BY 1 COLLATE binary" },
        // Only one that is needed has to exist.
        .{ "1/2/", "SELECT 1 COLLATE nope UNION ALL SELECT 2" },
        .{ "UnknownCollation", "SELECT 1 COLLATE nope UNION ALL SELECT 2 ORDER BY 1" },
        .{ "1/2/", "SELECT 1 COLLATE nope UNION ALL SELECT 2 ORDER BY 1 COLLATE rtrim" },
        .{ "UnknownCollation", "SELECT 1 UNION SELECT 2 COLLATE nope" },
        .{ "1/2/", "SELECT 1 COLLATE nocase UNION SELECT 2 COLLATE nope" },
        .{ "1/", "SELECT 1 COLLATE nope UNION SELECT 2 LIMIT 1" },
    });
}

test "compound: beside a COLLATE in the ORDER BY, the integers of a REAL column become real numbers" {
    var fixture: Fixture = undefined;
    // One row with 1.5 and `a`.
    try fixture.init(&.{
        .{ .sql = "CREATE TABLE t(r REAL, s TEXT)", .node = .{ .rows = &.{"\x03\x07\x0f\x3f\xf8\x00\x00\x00\x00\x00\x00a"} } },
    });
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    try expectAnswers(db, &.{
        .{ "1.5/2/", "SELECT r FROM t UNION SELECT 2 ORDER BY 1" },
        .{ "1.5/2.0/", "SELECT r FROM t UNION SELECT 2 ORDER BY 1 COLLATE binary" },
        .{ "1.5/2/", "SELECT r FROM t UNION ALL SELECT 2 ORDER BY 1 COLLATE binary" },
        .{ "1.5/2/", "SELECT CAST(r AS REAL) FROM t UNION SELECT 2 ORDER BY 1 COLLATE binary" },
        .{ "2/a/", "SELECT r FROM t EXCEPT SELECT 1.5 UNION SELECT s FROM t UNION SELECT 2 ORDER BY 1 COLLATE binary" },
        .{ "3.0|3/2.0|2/", "SELECT 2, 2 UNION SELECT r, 7 FROM t WHERE 0 UNION SELECT 3, 3 ORDER BY 2 DESC, 1 COLLATE nocase" },
    });
}

test "compound: ORDER BY, LIMIT, and OFFSET are about all rows" {
    var fixture: Fixture = undefined;
    try fixture.init(&test_tables);
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    try expectAnswers(db, &.{
        .{ "b/3/2/2/2/1/NULL/", "SELECT k FROM t UNION ALL SELECT v FROM u ORDER BY v DESC" },
        .{ "NULL|c/1|a/2|B/", "SELECT k, s FROM t UNION SELECT 2, 'b' ORDER BY k" },
        .{ "1|a/2|B/NULL|c/", "SELECT k, s FROM t UNION SELECT 2, 'b' ORDER BY s COLLATE nocase" },
        // The `LIMIT` and `OFFSET` can end in any of the `SELECT`s.
        .{ "2/2/", "SELECT k FROM t UNION ALL SELECT v FROM u LIMIT 2 OFFSET 3" },
        .{ "3/b/9/", "SELECT k FROM t UNION ALL SELECT v FROM u UNION ALL SELECT 9 LIMIT -1 OFFSET 5" },
        .{ "8/9/", "SELECT DISTINCT s FROM t UNION ALL SELECT 8 UNION ALL SELECT 9 LIMIT 5 OFFSET 3" },
        .{ "4/9/", "SELECT k FROM t WHERE 0 UNION ALL SELECT count(*) FROM t UNION ALL SELECT 9 LIMIT 2" },
        .{ "", "SELECT k FROM t UNION ALL SELECT v FROM u LIMIT 2 OFFSET 7" },
        .{ "1/2/", "SELECT k FROM t UNION ALL SELECT v FROM u ORDER BY 1 LIMIT 2 OFFSET 1" },
        .{ "1/2/", "SELECT k FROM t UNION SELECT v FROM u LIMIT 2 OFFSET 1" },
        .{ "2/3/", "SELECT 1 UNION SELECT 2 UNION ALL SELECT 3 ORDER BY 1 LIMIT 9 OFFSET 1" },
        .{ "DatatypeMismatch", "SELECT 1 UNION SELECT 2 LIMIT 'x'" },
        .{ "UnmatchedOrderTerm", "SELECT k FROM t UNION SELECT v FROM u ORDER BY s" },
        .{ "ColumnCountMismatch", "SELECT 1 UNION ALL SELECT * FROM t" },
    });
}

test "compound: nothing is computed that sqlite3 does not compute" {
    var fixture: Fixture = undefined;
    try fixture.init(&test_tables);
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    try expectAnswers(db, &.{
        .{ "1/IntegerOverflow", "SELECT 1 UNION ALL SELECT " ++ failing },
        .{ "1/", "SELECT 1 UNION ALL SELECT " ++ failing ++ " LIMIT 1" },
        .{ "3/", "SELECT 1 UNION ALL SELECT " ++ failing ++ " UNION ALL SELECT 3 LIMIT 1 OFFSET 2" },
        .{ "", "SELECT " ++ failing ++ " EXCEPT SELECT 1 LIMIT 0" },
        // The right side of these does not matter if nothing is on the left.
        .{ "", "SELECT 1 WHERE 0 EXCEPT SELECT " ++ failing },
        .{ "1/", "SELECT 1 WHERE 0 INTERSECT SELECT " ++ failing ++ " UNION SELECT 1" },
        .{ "4/", "SELECT 1 EXCEPT SELECT 1 EXCEPT SELECT " ++ failing ++ " UNION ALL SELECT 4" },
        .{ "IntegerOverflow", "SELECT 1 EXCEPT SELECT " ++ failing },
        .{ "IntegerOverflow", "SELECT " ++ failing ++ " INTERSECT SELECT 1 WHERE 0" },
        // All rows are needed for these, whatever the `LIMIT` says.
        .{ "IntegerOverflow", "SELECT 1 UNION SELECT " ++ failing ++ " LIMIT 2" },
        .{ "IntegerOverflow", "SELECT 1 UNION ALL SELECT " ++ failing ++ " ORDER BY 1 LIMIT 1" },
        // But not if a 1 is written there, and nothing else.
        .{ "1/", "SELECT 1 UNION ALL SELECT 2 UNION SELECT " ++ failing ++ " LIMIT (+1)" },
        .{ "IntegerOverflow", "SELECT 1 UNION SELECT 2 UNION ALL SELECT " ++ failing ++ " LIMIT 1" },
        .{ "IntegerOverflow", "SELECT 1 UNION SELECT " ++ failing ++ " LIMIT 1 OFFSET 0" },
        .{ "IntegerOverflow", "SELECT 1 UNION SELECT " ++ failing ++ " LIMIT '1'" },
        // The other columns of a row that comes too late for the `LIMIT` are not computed.
        .{ "a|a/", "SELECT s, s FROM t UNION ALL SELECT 'x', " ++ failing ++ " WHERE 0 ORDER BY 1 LIMIT 1" },
        .{ "NULL|c/", "SELECT k, CASE s WHEN 'b' THEN " ++ failing ++ " ELSE s END FROM t WHERE k IS NOT 1 AND (k IS NULL OR rowid = 4) UNION ALL SELECT 7, 7 ORDER BY 1 LIMIT 1" },
        .{ "IntegerOverflow", "SELECT k, CASE s WHEN 'b' THEN " ++ failing ++ " ELSE s END FROM t UNION SELECT 7, 7 ORDER BY 1 LIMIT 1" },
    });
}

test "compound: a prepared statement combines the rows anew each time it runs" {
    var fixture: Fixture = undefined;
    try fixture.init(&test_tables);
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, WatchedLock.wrap(fixture.file), .{});
    defer db.close();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    for ([_]struct { []const u8, [3][]const u8 }{
        .{ "SELECT k FROM t UNION ALL SELECT v FROM u LIMIT ?1 OFFSET ?2", .{ "2/2/", "1/", "2/3/b/" } },
        .{ "SELECT k FROM t UNION ALL SELECT v FROM u ORDER BY 1 LIMIT ?1 OFFSET ?2", .{ "2/2/", "NULL/", "2/3/b/" } },
        .{ "SELECT k FROM t INTERSECT SELECT v FROM u UNION SELECT k FROM t LIMIT ?1 OFFSET ?2", .{ "", "NULL/", "" } },
    }) |case| {
        errdefer std.debug.print("sql: {s}\n", .{case[0]});
        const statement = try db.prepare(case[0]);
        defer statement.deinit();
        for ([_][2]i64{ .{ 2, 3 }, .{ 1, 0 }, .{ -1, 4 } }, case[1]) |values, expected| {
            for (values, 1..) |value, number| try statement.bind(number, .{ .integer = value });
            // Stopping before the last row leaves nothing behind.
            {
                var rows = try statement.query();
                defer rows.deinit();
                _ = try rows.next();
                try testing.expectEqual(.shared, WatchedLock.level);
            }
            try testing.expectEqual(.none, WatchedLock.level);
            var rows = try statement.query();
            defer rows.deinit();
            out.clearRetainingCapacity();
            try writeRows(&out.writer, &rows);
            try testing.expectEqualStrings(expected, out.written());
            // The lock stays until the end, also if the last `SELECT` has no table.
            try testing.expectEqual(.shared, WatchedLock.level);
        }
    }
}

test "compound: marks are only for one INTERSECT, and the rest keeps its rows" {
    var set: RowSet = .init(testing.allocator, &.{.nocase});
    defer set.deinit();
    const texts = [_][]const u8{ "a", "b", "c", "d", "e" };
    for (texts) |text| for (0..2) |_| try set.add(&.{.{ .text = text }});
    try testing.expectEqual(5, set.rows.count());
    for ([_][]const u8{ "A", "B", "D", "x" }) |text| set.mark(&.{.{ .text = text }});
    set.keepMarked();
    try testing.expectEqual(3, set.rows.count());
    set.remove(&.{.{ .text = "B" }});
    try set.add(&.{.{ .text = "B" }});
    set.mark(&.{.{ .text = "b" }});
    set.keepMarked();
    try testing.expectEqual(1, set.rows.count());
    try testing.expectEqualStrings("B", set.rows.keys()[0][0].text);
    set.keepMarked();
    try testing.expectEqual(0, set.rows.count());
}

fn readCombined(gpa: Allocator, file: Storage) !void {
    const db: *Database = try .open(gpa, file, .{});
    defer db.close();
    defer testing.expectEqual(.none, WatchedLock.level) catch @panic("a lock is left");
    for ([_]struct { []const u8, []const []const u8 }{
        .{ "SELECT s || 'x' FROM t UNION ALL SELECT v || 'y' FROM u LIMIT 3 OFFSET '3' || ''", &.{ "bx", "2y", "3y" } },
        .{ "SELECT s || 'x' AS z FROM t UNION ALL SELECT v || 'y' FROM u ORDER BY z LIMIT '2' || ''", &.{ "2y", "3y" } },
        .{ "SELECT s || '' FROM t UNION SELECT v || '' FROM u INTERSECT SELECT s || '' FROM t EXCEPT SELECT 'c' || '' UNION ALL SELECT 'z' COLLATE nocase", &.{ "a", "B", "z" } },
    }) |case| {
        var rows = try db.query(case[0]);
        defer rows.deinit();
        for (case[1]) |expected| try testing.expectEqualStrings(expected, (try rows.next()).?[0].text.bytes);
        try testing.expectEqual(null, try rows.next());
    }
}

test "compound: failed reads and running out of memory are reported without a leak or a lock" {
    var fixture: Fixture = undefined;
    try fixture.init(&test_tables);
    defer fixture.deinit();
    try testing.checkAllAllocationFailures(testing.allocator, readCombined, .{WatchedLock.wrap(fixture.file)});
    // The header, page 1, and for the first statement the header again, page 2, and page 3.
    for (1..6) |n| {
        var fault: FaultStorage = .init(testing.allocator, .{ .n = n, .options = .{ .op = .read } });
        const file = try fault.wrap(try fixture.mem.open());
        defer file.close();
        try testing.expectError(error.InputOutput, readCombined(testing.allocator, WatchedLock.wrap(file)));
    }
}
