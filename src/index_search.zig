//! Finds which rows of a table can meet the conditions of a `WHERE` with one of its indexes, so that only these are read.
//!
//! A condition can be used if it compares a column with something that needs no value of the row: with `=`, `IS`, `IN`, `<`, `<=`, `>`, `>=`, or
//! `BETWEEN`, or with `IS NULL`. As in sqlite3, a `+` before the column makes it another expression. The items of an index are sorted by the values that its columns have in the
//! table, and with its own collations. So the comparison has to use the same collation, and may not convert the value of the column first, as
//! `s = CAST(5 AS INT)` does for a column with the type `TEXT`.
//!
//! The conditions have to settle the first columns of the index with `=`, `IS`, or `IN`, without a gap. After these, one more column can have limits: `<` and the
//! others. That can also be the first column. Of several indexes, the one with the most settled columns is used. The limits matter only between those that
//! have as many.
//!
//! All limits of a column count, and the closest one for each end is used. NULL is in no range. The two ends of a `BETWEEN` are two limits, and it can be that only
//! one of them can be used, as in `c BETWEEN 'a' COLLATE BINARY AND 'b'`.
//!
//! An index only tells which rows are worth reading. All conditions are still computed for these, also those that were used here. The rowids
//! are all collected before the first row is read, and are in ascending order. So the rows are read in the order of the table, as
//! without an index, and no page of the index is borrowed while they are.
//!
//! If that would be no gain or is in doubt, the answer is that any row can meet the conditions. This is so if one of the values is refused when it is computed, and
//! if there are about as many items to read as the file has pages.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Collation = @import("compare.zig").Collation;
const convert = @import("convert.zig");
const create_table = @import("create_table.zig");
const Definition = @import("create_table.zig").Definition;
const evaluate = @import("evaluate.zig");
const Expression = @import("evaluate.zig").Expression;
const Index = @import("table_index.zig").Index;
const index_cursor = @import("index_cursor.zig");
const IndexCursor = @import("index_cursor.zig").IndexCursor;
const isNull = @import("compare.zig").isNull;
const orderValues = @import("compare.zig").order;
const Pager = @import("pager.zig").Pager;
const Range = @import("rowid_range.zig").Range;
const resolve = @import("resolve.zig");
const Resolved = resolve.Expression;
const rowid_range = @import("rowid_range.zig");
const table_index = @import("table_index.zig");
const Term = @import("index_cursor.zig").Term;
const tree_fixture = @import("tree_fixture.zig");
const Value = @import("record.zig").Value;
const testing = std.testing;

/// The values that a column of an index can have. They are known only when the statement runs.
pub const Key = struct {
    /// The column is equal to one of these. None of them needs a value of the row.
    values: []const Expression,
    /// What is done with each of them before it is compared. The value of the column stays the same.
    conversion: evaluate.Rule.Conversion,
    /// Whether NULL is equal to NULL here. Otherwise it is equal to nothing.
    matches_null: bool,

    /// Computes the values. They are converted, different from each other, and in ascending order.
    fn compute(self: Key, memory: *evaluate.Memory, collation: Collation) evaluate.Error![]const Value {
        var computed: std.ArrayList(Value) = try .initCapacity(memory.uncounted(), self.values.len);
        for (self.values) |*expression| {
            const value = try computeValue(memory, expression, self.conversion);
            if (isNull(value) and !self.matches_null) continue;
            computed.appendAssumeCapacity(value);
        }
        const values = computed.items;
        std.mem.sortUnstable(Value, values, collation, struct {
            fn isBefore(by: Collation, a: Value, b: Value) bool {
                return orderValues(a, b, by) == .lt;
            }
        }.isBefore);
        var len: usize = 0;
        for (values) |value| {
            if (len > 0 and orderValues(values[len - 1], value, collation) == .eq) continue;
            values[len] = value;
            len += 1;
        }
        return values[0..len];
    }
};

fn computeValue(memory: *evaluate.Memory, expression: *const Expression, conversion: evaluate.Rule.Conversion) evaluate.Error!Value {
    const value = try evaluate.evaluate(memory, expression, &.{});
    return switch (conversion) {
        .none => value,
        .numeric => convert.applyAffinity(memory.uncounted(), value, .numeric),
        .text => convert.applyAffinity(memory.uncounted(), value, .text),
    };
}

/// The smallest and the largest value that a column of an index can have. They are known only when the statement runs.
pub const Limits = struct {
    /// What the column is greater than, or equal to. All of these count.
    lower: []const Limit,
    /// What the column is less than, or equal to. If this is empty, `lower` is not.
    upper: []const Limit,

    /// One side of a comparison.
    pub const Limit = struct {
        /// It needs no value of the row.
        value: Expression,
        /// What is done with it before it is compared. The value of the column stays the same.
        conversion: evaluate.Rule.Conversion,
        /// Whether the column can be equal to it.
        is_inclusive: bool,
    };

    /// A `Limit` once its value is computed.
    const End = struct { value: Value, is_inclusive: bool };

    /// Those that count of each side. null if there is none.
    const Ends = struct { lower: ?End, upper: ?End };

    /// Returns null if no value can meet the conditions, because one of the limits is NULL.
    fn compute(self: *const Limits, memory: *evaluate.Memory, collation: Collation) evaluate.Error!?Ends {
        var has_null = false;
        const lower = try closest(memory, self.lower, collation, .gt, &has_null);
        const upper = try closest(memory, self.upper, collation, .lt, &has_null);
        return if (has_null) null else .{ .lower = lower, .upper = upper };
    }

    /// Of two limits, the closer one comes in the order `closer` after the other one. Computes all of them, and sets `has_null` if one is NULL.
    fn closest(memory: *evaluate.Memory, limits: []const Limit, collation: Collation, closer: std.math.Order, has_null: *bool) evaluate.Error!?End {
        var found: ?End = null;
        for (limits) |*limit| {
            const value = try computeValue(memory, &limit.value, limit.conversion);
            if (isNull(value)) has_null.* = true;
            if (found) |end| {
                const by_value = orderValues(value, end.value, collation);
                if (by_value != closer and (by_value != .eq or limit.is_inclusive)) continue;
            }
            found = .{ .value = value, .is_inclusive = limit.is_inclusive };
        }
        return found;
    }
};

/// An index, and what the conditions say about its first columns. `Finder` makes it.
pub const Search = struct {
    root_page: u32,
    /// How many values come before the rowid in each item.
    key_len: usize,
    /// How the items are sorted by each of `keys`, and then by the column of `limits`.
    terms: []const Term,
    /// There is at least one, unless there are `limits`.
    keys: []const Key,
    /// What the conditions say about the column after those of `keys`. null if that is nothing.
    limits: ?Limits = null,

    /// Every file can take this many steps. One with many rows on a page needs more of them than it has pages.
    const min_steps = 4096;
    /// So that the memory for the rowids has a limit, however large the file is. Each takes 16 bytes.
    const max_steps = 1 << 20;

    /// Returns the rowids in the items that have the values of `keys` and are within `limits`, in the form of `rowid_range.Set.ranges`. Each of them has to be one of a row.
    /// Returns null if the index should not be used. `gpa` owns the result, and the rowids do not count for the budget of `memory`. Some values stay in `memory`.
    pub fn find(self: *const Search, gpa: Allocator, memory: *evaluate.Memory, pager: *Pager, usable_size: u32) index_cursor.Error!?[]const Range {
        const arena = memory.uncounted();
        // All of them are computed first, because one that is refused counts even if another one leaves no rows.
        var lists = try arena.alloc([]const Value, self.keys.len);
        for (lists, self.keys, self.terms[0..self.keys.len]) |*list, key, term| list.* = key.compute(memory, term.collation) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return null,
        };
        var ends: Limits.Ends = .{ .lower = null, .upper = null };
        if (self.limits) |*limits| ends = limits.compute(memory, self.terms[self.keys.len].collation) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return null,
        } orelse return &.{};
        for (lists) |list| if (list.len == 0) return &.{};

        // There is one search for each way to take a value from every list. The other conditions are computed for the rows anyway, so if that is too
        // much, the last columns can be left out.
        const limit = std.math.clamp(pager.page_count, min_steps, max_steps);
        while (lists.len > 1 and countSearches(lists) > limit) lists.len -= 1;
        const places = try arena.alloc(usize, lists.len);
        @memset(places, 0);
        const walk: ItemWalk = try .init(arena, self, lists.len, ends);

        var cursor: IndexCursor = .init(pager, usable_size, self.root_page);
        defer cursor.deinit();
        var found: std.ArrayList(Range) = .empty;
        defer found.deinit(gpa);
        // A search, an item, and an overflow page of one are a step each.
        var steps: usize = 0;
        while (true) {
            for (walk.start[0..lists.len], walk.stop[0..lists.len], lists, places) |*start, *stop, list, place| {
                start.* = list[place];
                stop.* = list[place];
            }
            steps += 1;
            if (steps > limit) return null;
            var is_at_item = try cursor.seek(self.terms, walk.start, walk.start_bound);
            while (is_at_item and try walk.isWithin(&cursor)) : (is_at_item = try cursor.next()) {
                steps += 1 + try cursor.overflowPageCount();
                if (steps > limit) return null;
                const rowid = try cursor.readRowid(self.key_len);
                try found.append(gpa, .{ .first = rowid, .last = rowid });
            }
            if (!advance(places, lists)) return try rowid_range.merge(gpa, &found);
        }
    }

    /// Which items are read for one value from every list. They follow each other in the index.
    const ItemWalk = struct {
        terms: []const Term,
        /// How many of `start` and `stop` are values from the lists. The caller sets these. One more can follow for the column of `limits`.
        key_count: usize,
        /// The first item is where `seek` goes with these two.
        start: []Value,
        start_bound: index_cursor.Bound,
        stop: []Value,
        /// The last item is the one before this bound of `stop`. If this is null, it is the last one with the values from the lists.
        stop_bound: ?index_cursor.Bound,

        fn init(arena: Allocator, search: *const Search, key_count: usize, ends: Limits.Ends) Allocator.Error!ItemWalk {
            var first: ?Limits.End = null;
            var last: ?Limits.End = null;
            // If a column before it was left out, the items are not sorted by this one.
            if (search.limits != null and key_count == search.keys.len) {
                // NULL comes before all other values, and it is in no range.
                first = ends.lower orelse .{ .value = .null, .is_inclusive = false };
                last = ends.upper;
                if (search.terms[key_count].is_descending) std.mem.swap(?Limits.End, &first, &last);
            }
            const walk: ItemWalk = .{
                .terms = search.terms,
                .key_count = key_count,
                .start = try arena.alloc(Value, key_count + @intFromBool(first != null)),
                .start_bound = if (first == null or first.?.is_inclusive) .first else .after,
                .stop = try arena.alloc(Value, key_count + @intFromBool(last != null)),
                .stop_bound = if (last) |end| (if (end.is_inclusive) .after else .first) else null,
            };
            if (first) |end| walk.start[key_count] = end.value;
            if (last) |end| walk.stop[key_count] = end.value;
            return walk;
        }

        /// Whether the item of `cursor`, which is not before the first one, is one of them.
        fn isWithin(self: *const ItemWalk, cursor: *const IndexCursor) index_cursor.Error!bool {
            const bound = self.stop_bound orelse return cursor.startsWith(self.terms, self.start[0..self.key_count]);
            return cursor.isBefore(self.terms, self.stop, bound);
        }
    };

    fn countSearches(lists: []const []const Value) usize {
        var count: usize = 1;
        for (lists) |list| count *|= list.len;
        return count;
    }

    /// Goes to the next way to take a value from every list. Returns false after the last one.
    fn advance(places: []usize, lists: []const []const Value) bool {
        var i = places.len;
        while (i > 0) {
            i -= 1;
            places[i] += 1;
            if (places[i] < lists[i].len) return true;
            places[i] = 0;
        }
        return false;
    }
};

/// Takes the conditions of a statement on one table, and finds the index for them.
pub const Finder = struct {
    arena: Allocator,
    definition: *const Definition,
    /// The value of each variable of the statement.
    variables: []const Value,
    indexes: []const Index,
    /// What is known of each column of the table. Empty if there are no indexes.
    columns: []Known,

    const Known = struct {
        /// For `IS NULL`, which compares with no collation.
        null_key: ?Key = null,
        by_collation: std.EnumArray(Collation, ?Key) = .initFill(null),
        lower: std.EnumArray(Collation, std.ArrayList(Limits.Limit)) = .initFill(.empty),
        upper: std.EnumArray(Collation, std.ArrayList(Limits.Limit)) = .initFill(.empty),
    };

    /// Which end of a range a limit is.
    const Side = enum { lower, upper };

    /// `indexes` are those that can be used of the table with this `definition`, which has rowids. Each of them can still have `Index.is_usable` as false.
    pub fn init(arena: Allocator, definition: *const Definition, variables: []const Value, indexes: []const Index) Allocator.Error!Finder {
        const columns = try arena.alloc(Known, if (indexes.len > 0) definition.columns.len else 0);
        @memset(columns, .{});
        return .{ .arena = arena, .definition = definition, .variables = variables, .indexes = indexes, .columns = columns };
    }

    /// Takes one of the conditions between the outer `AND`s. `prepared` was made from it. `uses` are the places that it needs, each
    /// as often as it is written.
    pub fn add(self: *Finder, condition: *const Resolved, prepared: *const Expression, uses: []const usize) Allocator.Error!void {
        if (self.columns.len == 0) return;
        const inner = resolve.withoutCollate(condition);
        if (inner.* == .between) return self.addBetween(&inner.between, &prepared.between, uses.len == 1);
        // If the column is the only value of the row, the other side is a constant.
        if (uses.len != 1) return;
        switch (inner.*) {
            .unary => |*unary| if (unary.operator == .is_null) self.addNull(unary.operand),
            .binary => |*binary| switch (binary.operator) {
                .equal, .is => switch (prepared.*) {
                    .null_test => self.addNull(binary.left),
                    .comparison => |*comparison| {
                        const is_left = columnOf(binary.left) != null;
                        const value = if (is_left) comparison.right else comparison.left;
                        self.addValues(if (is_left) binary.left else binary.right, .{
                            .values = try self.arena.dupe(Expression, value[0..1]),
                            .conversion = comparison.rule.conversion,
                            .matches_null = comparison.operator == .is,
                        }, comparison.rule.collation);
                    },
                    // `n IS TRUE` is no comparison.
                    else => {},
                },
                .less, .less_equal, .greater, .greater_equal => try self.addComparison(binary, &prepared.comparison),
                else => {},
            },
            .in => |*in| if (prepared.* == .in) self.addValues(in.value, .{
                .values = prepared.in.items,
                .conversion = prepared.in.rule.conversion,
                .matches_null = false,
            }, prepared.in.rule.collation),
            else => {},
        }
    }

    /// The index in `Definition.columns`, if the expression is only a column that is not the rowid, with at most a `COLLATE` around it.
    fn columnOf(expression: *const Resolved) ?usize {
        const inner = resolve.withoutCollate(expression);
        return if (inner.* == .name and inner.name == .column) inner.name.column.index else null;
    }

    fn addNull(self: *Finder, operand: *const Resolved) void {
        const column = columnOf(operand) orelse return;
        self.columns[column].null_key = .{ .values = &.{.{ .constant = .null }}, .conversion = .none, .matches_null = true };
    }

    fn addValues(self: *Finder, operand: *const Resolved, key: Key, collation: Collation) void {
        const column = columnOf(operand) orelse return;
        if (!keepsValues(self.definition.columns[column].affinity, key.conversion)) return;
        const slot = self.columns[column].by_collation.getPtr(collation);
        // One value is better than a list. Otherwise, the first condition is as good as any.
        if (slot.*) |known| if (known.values.len == 1 or key.values.len > 1) return;
        slot.* = key;
    }

    /// Takes a comparison with `<`, `<=`, `>`, or `>=`. At most one side is a column.
    fn addComparison(self: *Finder, binary: *const Resolved.Binary, comparison: *const Expression.Compared) Allocator.Error!void {
        const is_left = columnOf(binary.left) != null;
        const is_less = comparison.operator == .less or comparison.operator == .less_equal;
        try self.addLimit(if (is_left) binary.left else binary.right, if (is_less == is_left) .upper else .lower, .{
            .value = (if (is_left) comparison.right else comparison.left).*,
            .conversion = comparison.rule.conversion,
            .is_inclusive = comparison.operator == .less_equal or comparison.operator == .greater_equal,
        }, comparison.rule.collation);
    }

    /// Takes each end that needs no value of the row. If `needs_one_value`, that is so for both if the value is a column.
    fn addBetween(self: *Finder, between: *const Resolved.Between, prepared: *const Expression.Between, needs_one_value: bool) Allocator.Error!void {
        if (columnOf(between.value) == null) return;
        if (needs_one_value or try self.isConstant(between.lower)) {
            try self.addLimit(between.value, .lower, .{ .value = prepared.lower.*, .conversion = prepared.lower_rule.conversion, .is_inclusive = true }, prepared.lower_rule.collation);
        }
        if (needs_one_value or try self.isConstant(between.upper)) {
            try self.addLimit(between.value, .upper, .{ .value = prepared.upper.*, .conversion = prepared.upper_rule.conversion, .is_inclusive = true }, prepared.upper_rule.collation);
        }
    }

    fn isConstant(self: *const Finder, resolved: *const Resolved) Allocator.Error!bool {
        var preparer: evaluate.Preparer = .{ .arena = self.arena, .definitions = &.{self.definition}, .variables = self.variables };
        _ = preparer.prepare(resolved) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            // The whole condition was not refused, so this is in a part of it whose value does not matter.
            else => return false,
        };
        return preparer.columns.items.len == 0;
    }

    fn addLimit(self: *Finder, operand: *const Resolved, side: Side, limit: Limits.Limit, collation: Collation) Allocator.Error!void {
        const column = columnOf(operand) orelse return;
        if (!keepsValues(self.definition.columns[column].affinity, limit.conversion)) return;
        const known = &self.columns[column];
        const limits = switch (side) {
            .lower => known.lower.getPtr(collation),
            .upper => known.upper.getPtr(collation),
        };
        try limits.append(self.arena, limit);
    }

    /// Whether the conversion changes no value that a column with this affinity can have.
    fn keepsValues(affinity: create_table.Affinity, conversion: evaluate.Rule.Conversion) bool {
        return switch (conversion) {
            .none => true,
            .numeric => switch (affinity) {
                .integer, .real, .numeric => true,
                .text, .blob => false,
            },
            .text => affinity == .text,
        };
    }

    /// Returns null if no index helps with the conditions that were added.
    pub fn choose(self: *const Finder) Allocator.Error!?Search {
        if (self.columns.len == 0) return null;
        var best: ?Search = null;
        for (self.indexes) |*index| {
            if (!index.is_usable) continue;
            const found = try self.searchOf(index) orelse continue;
            if (best == null or isBetter(&found, &best.?)) best = found;
        }
        return best;
    }

    fn isBetter(a: *const Search, b: *const Search) bool {
        if (a.keys.len != b.keys.len) return a.keys.len > b.keys.len;
        if (countLists(a) != countLists(b)) return countLists(a) < countLists(b);
        return countSides(a) > countSides(b);
    }

    /// How many ends the range after the settled columns has.
    fn countSides(search: *const Search) usize {
        const limits = if (search.limits) |*limits| limits else return 0;
        return @as(usize, @intFromBool(limits.lower.len > 0)) + @intFromBool(limits.upper.len > 0);
    }

    fn countLists(search: *const Search) usize {
        var count: usize = 0;
        for (search.keys) |key| count += @intFromBool(key.values.len > 1);
        return count;
    }

    fn searchOf(self: *const Finder, index: *const Index) Allocator.Error!?Search {
        var terms: std.ArrayList(Term) = .empty;
        var keys: std.ArrayList(Key) = .empty;
        var limits: ?Limits = null;
        for (index.key, 0..) |*column, i| {
            // A column that is there twice would be looked for with each pair of values from its list.
            if (isRepeated(index.key[0..i], column)) break;
            const collation = Collation.parse(column.collation) catch break;
            const key = self.keyOf(column, collation);
            if (key == null) limits = self.limitsOf(column, collation) orelse break;
            try terms.append(self.arena, .{ .collation = collation, .is_descending = column.is_descending });
            // The items with different values of this column are not sorted by the next one.
            try keys.append(self.arena, key orelse break);
        }
        if (keys.items.len == 0 and limits == null) return null;
        return .{ .root_page = index.root_page, .key_len = index.key.len, .terms = terms.items, .keys = keys.items, .limits = limits };
    }

    fn isRepeated(before: []const create_table.IndexColumn, column: *const create_table.IndexColumn) bool {
        for (before) |*other| if (std.meta.eql(other.source, column.source)) return true;
        return false;
    }

    fn keyOf(self: *const Finder, column: *const create_table.IndexColumn, collation: Collation) ?Key {
        const known = switch (column.source) {
            .column => |i| &self.columns[i],
            .rowid, .expression => return null,
        };
        return known.null_key orelse known.by_collation.get(collation);
    }

    fn limitsOf(self: *const Finder, column: *const create_table.IndexColumn, collation: Collation) ?Limits {
        const known = switch (column.source) {
            .column => |i| &self.columns[i],
            .rowid, .expression => return null,
        };
        const limits: Limits = .{ .lower = known.lower.get(collation).items, .upper = known.upper.get(collation).items };
        return if (limits.lower.len > 0 or limits.upper.len > 0) limits else null;
    }
};

/// Writes the index that is chosen for `condition`, with the number of values that it has for each settled column, and the
/// ends of the range after these.
fn chosen(arena: Allocator, table: []const u8, indexes: []const []const u8, condition: []const u8) ![]const u8 {
    const parsed = (try create_table.parseWithIndexes(arena, table)).?;
    var collector: table_index.Collector = try .init(arena, arena, .{ .schema_format = 4, .page_count = 100 }, .{
        .name = "t",
        .root_page = 2,
        .definition = parsed.definition,
        .automatic_indexes = parsed.automatic_indexes.?,
    });
    for (indexes, 1..) |sql, i| try collector.addCreated(try std.fmt.allocPrint(arena, "i{d}", .{i}), sql, @intCast(i));
    const entry = try arena.create(@import("schema.zig").Entry);
    entry.* = .{ .object = .{ .table = .{ .definition = parsed.definition } }, .name = "t", .table_name = "t", .root_page = 2, .sql = table };
    var reader: @import("sql_select.zig").Reader = .init(arena, try std.fmt.allocPrint(arena, "SELECT a AS z, +a AS p FROM t WHERE {s}", .{condition}));
    const select = (try reader.next()).?;
    const query = try arena.create(resolve.Query);
    query.* = try resolve.resolve(arena, &select, entry[0..1]);

    var uses: std.ArrayList(usize) = .empty;
    var preparer: evaluate.Preparer = .{ .arena = arena, .definitions = &.{&parsed.definition}, .variables = &.{.null}, .uses = &uses };
    var finder: Finder = try .init(arena, &parsed.definition, preparer.variables, collector.indexes.items);
    const conditions: @import("conditions.zig").Conditions = try .init(arena, query);
    for (conditions.list.items) |one| {
        uses.clearRetainingCapacity();
        const prepared = try arena.create(Expression);
        prepared.* = (try preparer.prepareCondition(one.expression)).expression;
        try finder.add(one.expression, prepared, uses.items);
    }
    const search = try finder.choose() orelse return "none";
    var out: std.Io.Writer.Allocating = .init(arena);
    // The root pages count from 1 too, and page 1 is never one of an index.
    try out.writer.print("i{d}:", .{search.root_page});
    for (search.keys) |key| try out.writer.print(" {d}", .{key.values.len});
    if (search.limits) |limits| {
        if (limits.lower.len > 0) try out.writer.writeAll(" lower");
        if (limits.upper.len > 0) try out.writer.writeAll(" upper");
    }
    return out.written();
}

test "index_search: an index is chosen for the conditions that settle its first columns" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const table = "CREATE TABLE t(id INTEGER PRIMARY KEY, a INT, b TEXT, c TEXT COLLATE NOCASE, r REAL, v)";
    const indexes = [_][]const u8{
        "CREATE INDEX i1 ON u(a)", // Page 1 and another table.
        "CREATE INDEX i2 ON t(a, b DESC, r)",
        "CREATE INDEX i3 ON t(b)",
        "CREATE INDEX i4 ON t(c)",
        "CREATE INDEX i5 ON t(c COLLATE binary)",
        "CREATE INDEX i6 ON t(v, v COLLATE nocase, a)",
        "CREATE INDEX i7 ON t(r) WHERE r > 0",
        "CREATE INDEX i8 ON t(r, a + 1)",
        "CREATE INDEX i9 ON t(id, r)",
    };
    for ([_][2][]const u8{
        .{ "i2: 1", "a = 1" },
        .{ "i2: 1", "2 - 1 IS a" },
        .{ "i2: 1", "a = ?1" },
        .{ "i2: 1", "z = 1" },
        .{ "i2: 1", "(a = 1) COLLATE nocase" },
        .{ "i2: 3", "a IN (1, 2, NULL)" },
        .{ "i2: 1", "a IS NULL" },
        .{ "i2: 1", "a ISNULL" },
        .{ "i2: 1", "a = CAST('1' AS TEXT)" },
        .{ "i2: 1 1", "b = 'x' AND a = 1" },
        .{ "i2: 1 2 1", "r = 1.5 AND b IN (1, 2) AND a = 1" },
        .{ "i2: 1", "r = 1.5 AND a = 1" },
        // The first of several conditions, but one value is better than a list.
        .{ "i2: 1", "a IN (1, 2) AND a = 1" },
        .{ "i2: 2", "a IN (1, 2) AND a IN (1, 2, 3)" },
        .{ "i2: 2 1", "a IN (1, 2) AND b = 'x'" },
        // As many columns, but no list.
        .{ "i4: 1", "b IN ('x', 'y') AND c = 'x'" },
        .{ "i3: 1", "b = 5" },
        .{ "i3: 1", "b IN (CAST(5 AS INT))" },
        .{ "i3: 1", "b = CAST(5 AS BLOB)" },
        .{ "i4: 1", "c = 'x'" },
        .{ "i5: 1", "c = 'x' COLLATE binary" },
        .{ "i5: 2", "c COLLATE binary IN ('x', 'y')" },
        .{ "i4: 1", "c COLLATE rtrim IS NULL" },
        .{ "i6: 1", "v = 1 AND a > 1" },
        .{ "i2: 1", "v <> 1 AND a = 1" },
        // The column is converted, or compared with a collation that no index has.
        .{ "none", "b = CAST(5 AS INT)" },
        .{ "none", "v = CAST(5 AS REAL)" },
        .{ "none", "b = 'x' COLLATE nocase" },
        .{ "none", "c COLLATE rtrim = 'x'" },
        .{ "none", "+a = 1" },
        .{ "none", "p = 1" },
        .{ "none", "+(a = 1)" },
        .{ "none", "a = a" },
        .{ "none", "a = b" },
        .{ "none", "a IN (1, b)" },
        .{ "none", "a = id" },
        .{ "none", "a IS TRUE" },
        .{ "none", "a IS NOT 1" },
        .{ "none", "a IS NOT NULL" },
        .{ "none", "a NOT IN (1, 2)" },
        .{ "i2: lower", "a > 1 AND b > 'x'" },
        .{ "none", "a = 1 OR a = 2" },
        .{ "none", "b LIKE 'x'" },
        .{ "none", "r = 1" },
        .{ "none", "id = 1" },
        .{ "none", "1" },
    }) |case| {
        errdefer std.debug.print("WHERE {s}\n", .{case[1]});
        try testing.expectEqualStrings(case[0], try chosen(arena_state.allocator(), table, &indexes, case[1]));
    }
}

test "index_search: the limits of the column after the settled ones are used" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const table = "CREATE TABLE t(id INTEGER PRIMARY KEY, a INT, b TEXT, c TEXT COLLATE NOCASE, r REAL, v)";
    const indexes = [_][]const u8{
        "CREATE INDEX i1 ON u(a)", // Page 1 and another table.
        "CREATE INDEX i2 ON t(a, b DESC, r)",
        "CREATE INDEX i3 ON t(c)",
        "CREATE INDEX i4 ON t(c COLLATE binary)",
        "CREATE INDEX i5 ON t(v, v COLLATE nocase, a)",
        "CREATE INDEX i6 ON t(r) WHERE r > 0",
        "CREATE INDEX i7 ON t(r, a + 1)",
        "CREATE INDEX i8 ON t(id, r)",
    };
    for ([_][2][]const u8{
        .{ "i2: lower", "a > 1" },
        .{ "i2: lower", "a >= ?1" },
        .{ "i2: upper", "a < 1" },
        .{ "i2: upper", "a <= 1" },
        .{ "i2: upper", "1 > a" },
        .{ "i2: lower", "1 <= a" },
        .{ "i2: lower upper", "a BETWEEN 1 AND 2" },
        .{ "i2: lower upper", "(z BETWEEN 1 AND 2) COLLATE nocase" },
        .{ "i2: lower upper", "a > 1 AND a < 5 AND a > 2" },
        .{ "i2: 1 lower", "a = 1 AND b > 'x'" },
        .{ "i2: 2 lower upper", "b BETWEEN 'a' AND 'b' AND a IN (1, 2)" },
        .{ "i2: 1 1 upper", "r < 5 AND a IS NULL AND b = 'x'" },
        // A column with limits ends what is settled, and one without a condition does too.
        .{ "i2: lower", "a > 1 AND b = 'x'" },
        .{ "i2: 1", "a = 1 AND r > 5" },
        .{ "i2: 1", "a = 1 AND a > 0" },
        // Settled columns count more than limits, and two ends more than one.
        .{ "i5: 1", "a > 1 AND a < 5 AND v = 1" },
        .{ "i2: 1 upper", "v = 1 AND a = 1 AND b < 'x'" },
        .{ "i5: lower upper", "a > 1 AND v BETWEEN 1 AND 2" },
        // Each end has its own collation and conversion, and can need a value of the row.
        .{ "i3: lower upper", "c BETWEEN 'a' AND 'b'" },
        .{ "i4: lower upper", "c COLLATE binary BETWEEN 'a' AND 'b'" },
        .{ "i3: upper", "c BETWEEN 'a' COLLATE binary AND 'B'" },
        .{ "i3: lower", "c BETWEEN 'a' AND 'B' COLLATE binary" },
        .{ "i3: lower", "c BETWEEN 'a' AND 'B' COLLATE rtrim" },
        .{ "i5: upper", "v BETWEEN CAST(5 AS INT) AND 9" },
        .{ "i2: lower", "a BETWEEN 1 + 1 AND id" },
        .{ "i2: upper", "a BETWEEN b AND ?1" },
        // No limit that can be used.
        .{ "none", "a BETWEEN b AND id" },
        .{ "none", "a BETWEEN a AND a" },
        .{ "none", "1 BETWEEN a AND 5" },
        .{ "none", "a NOT BETWEEN 1 AND 2" },
        .{ "none", "a BETWEEN 1 AND 2 OR a > 5" },
        .{ "none", "a < b" },
        .{ "none", "+a > 1" },
        .{ "none", "a + 1 > 1" },
        .{ "none", "b > CAST(5 AS INT)" },
        .{ "none", "v < CAST(5 AS REAL)" },
        .{ "none", "c > 'x' COLLATE rtrim" },
        .{ "none", "b > 'x'" },
        .{ "none", "r > 1" },
        .{ "none", "id > 1" },
        .{ "none", "c GLOB 'x*'" },
    }) |case| {
        errdefer std.debug.print("WHERE {s}\n", .{case[1]});
        try testing.expectEqualStrings(case[0], try chosen(arena_state.allocator(), table, &indexes, case[1]));
    }
}

/// The items are sorted by an integer, and then by a text from its end. They are (1, `b`, 3), (1, `a`, 9), (2, `a`, 1), (2, `a`, 2), (2, `a`, 3),
/// and (4, `a`, 8).
const two_columns = [_]tree_fixture.Node{.{ .index_items = &.{ "\x04\x01\x0f\x01\x01b\x03", "\x04\x01\x0f\x01\x01a\x09", "\x04\x01\x0f\x01\x02a\x01", "\x04\x01\x0f\x01\x02a\x02", "\x04\x01\x0f\x01\x02a\x03", "\x04\x01\x0f\x01\x04a\x08" } }};

fn integer(comptime value: i64) Expression {
    return .{ .constant = .{ .integer = value } };
}

fn keyOfList(values: []const Expression) Key {
    return .{ .values = values, .conversion = .numeric, .matches_null = false };
}

test "index_search: the rowids of all items with the values are found once, in ascending order" {
    const a: Expression = .{ .constant = .{ .text = "a" } };
    const b: Expression = .{ .constant = .{ .text = "b" } };
    const one = integer(1);
    const two = integer(2);
    const failing: Expression = .{ .call = .{ .function = try @import("functions.zig").find("abs", 1), .arguments = &.{integer(std.math.minInt(i64))}, .collation = .binary } };
    for ([_]struct { []const Key, ?[]const Range }{
        .{ &.{keyOfList(&.{one})}, &.{ .{ .first = 3, .last = 3 }, .{ .first = 9, .last = 9 } } },
        .{ &.{ keyOfList(&.{one}), keyOfList(&.{a}) }, &.{.{ .first = 9, .last = 9 }} },
        .{ &.{ keyOfList(&.{ two, one, .{ .constant = .null }, .{ .constant = .{ .text = "2.0" } } }), keyOfList(&.{ b, a, b }) }, &.{ .{ .first = 1, .last = 3 }, .{ .first = 9, .last = 9 } } },
        .{ &.{keyOfList(&.{integer(3)})}, &.{} },
        .{ &.{keyOfList(&.{integer(5)})}, &.{} },
        .{ &.{ keyOfList(&.{one}), keyOfList(&.{.{ .constant = .null }}) }, &.{} },
        .{ &.{.{ .values = &.{.{ .constant = .null }}, .conversion = .none, .matches_null = true }}, &.{} },
        // A value that is refused, even if another one leaves no rows.
        .{ &.{ keyOfList(&.{.{ .constant = .null }}), keyOfList(&.{ a, failing }) }, null },
    }, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        var fixture: tree_fixture.Fixture = undefined;
        try fixture.init(&two_columns, .{});
        defer fixture.deinit();
        var budget: evaluate.Budget = .{ .gpa = testing.allocator };
        var memory: evaluate.Memory = .init(&budget);
        defer memory.deinit();
        const terms: []const Term = &.{ .{}, .{ .is_descending = true } };
        const search: Search = .{ .root_page = 2, .key_len = 2, .terms = terms[0..case[0].len], .keys = case[0] };
        const found = try search.find(testing.allocator, &memory, &fixture.pager, tree_fixture.test_usable_size);
        defer if (found) |ranges| testing.allocator.free(ranges);
        try testing.expectEqualDeep(case[1], found);
        try testing.expectEqual(0, fixture.borrowed());
    }
}

fn limitOf(value: Expression, is_inclusive: bool) Limits.Limit {
    return .{ .value = value, .conversion = .none, .is_inclusive = is_inclusive };
}

fn expectFound(expected: ?[]const Range, nodes: []const tree_fixture.Node, search: Search) !void {
    var fixture: tree_fixture.Fixture = undefined;
    try fixture.init(nodes, .{});
    defer fixture.deinit();
    var budget: evaluate.Budget = .{ .gpa = testing.allocator };
    var memory: evaluate.Memory = .init(&budget);
    defer memory.deinit();
    const found = try search.find(testing.allocator, &memory, &fixture.pager, tree_fixture.test_usable_size);
    defer if (found) |ranges| testing.allocator.free(ranges);
    try testing.expectEqualDeep(expected, found);
    try testing.expectEqual(0, fixture.borrowed());
}

test "index_search: the rowids of all items within the limits are found, in both directions of a column" {
    // One column. The items are (NULL, 5), (1, 3), (1, 9), (3, 1), (`a`, 4), and the same from the end.
    const ascending = [_]tree_fixture.Node{.{ .index_items = &.{ "\x03\x00\x01\x05", "\x03\x01\x01\x01\x03", "\x03\x01\x01\x01\x09", "\x03\x01\x01\x03\x01", "\x03\x0f\x01a\x04" } }};
    const descending = [_]tree_fixture.Node{.{ .index_items = &.{ "\x03\x0f\x01a\x04", "\x03\x01\x01\x03\x01", "\x03\x01\x01\x01\x03", "\x03\x01\x01\x01\x09", "\x03\x00\x01\x05" } }};
    const one = integer(1);
    const null_value: Expression = .{ .constant = .null };
    const failing: Expression = .{ .call = .{ .function = try @import("functions.zig").find("abs", 1), .arguments = &.{integer(std.math.minInt(i64))}, .collation = .binary } };
    for ([_]struct { []const Limits.Limit, []const Limits.Limit, ?[]const i64 }{
        .{ &.{limitOf(one, false)}, &.{}, &.{ 1, 4 } },
        .{ &.{limitOf(one, true)}, &.{}, &.{ 1, 3, 4, 9 } },
        .{ &.{limitOf(integer(2), true)}, &.{}, &.{ 1, 4 } },
        .{ &.{limitOf(.{ .constant = .{ .text = "a" } }, false)}, &.{}, &.{} },
        // NULL is in no range.
        .{ &.{}, &.{limitOf(one, false)}, &.{} },
        .{ &.{}, &.{limitOf(one, true)}, &.{ 3, 9 } },
        .{ &.{}, &.{limitOf(integer(9), false)}, &.{ 1, 3, 9 } },
        .{ &.{}, &.{limitOf(.{ .constant = .{ .blob = "" } }, false)}, &.{ 1, 3, 4, 9 } },
        .{ &.{limitOf(one, true)}, &.{limitOf(integer(3), false)}, &.{ 3, 9 } },
        .{ &.{limitOf(one, false)}, &.{limitOf(integer(3), true)}, &.{1} },
        .{ &.{limitOf(integer(3), true)}, &.{limitOf(one, true)}, &.{} },
        .{ &.{limitOf(one, false)}, &.{limitOf(one, true)}, &.{} },
        // The closest of several, and if they are equal, the one that leaves out the value.
        .{ &.{ limitOf(integer(0), false), limitOf(one, true), limitOf(one, false), limitOf(one, true) }, &.{}, &.{ 1, 4 } },
        .{ &.{}, &.{ limitOf(integer(9), true), limitOf(integer(3), false), limitOf(integer(3), true), limitOf(integer(5), true) }, &.{ 3, 9 } },
        // A limit that is NULL, and one that is refused, even if another one leaves no rows.
        .{ &.{limitOf(one, true)}, &.{limitOf(null_value, true)}, &.{} },
        .{ &.{ limitOf(null_value, false), limitOf(one, true) }, &.{}, &.{} },
        .{ &.{limitOf(null_value, false)}, &.{limitOf(failing, false)}, null },
    }, 0..) |case, i| for ([_]bool{ false, true }) |is_descending| {
        errdefer std.debug.print("case {d}, descending: {}\n", .{ i, is_descending });
        var ranges: [4]Range = undefined;
        const expected: ?[]const Range = if (case[2]) |rowids| expected: {
            var list: std.ArrayList(Range) = .initBuffer(&ranges);
            for (rowids) |rowid| {
                const previous = list.getLastOrNull();
                if (previous != null and previous.?.last + 1 == rowid) list.items[list.items.len - 1].last = rowid else list.appendAssumeCapacity(.{ .first = rowid, .last = rowid });
            }
            break :expected list.items;
        } else null;
        try expectFound(expected, if (is_descending) &descending else &ascending, .{
            .root_page = 2,
            .key_len = 1,
            .terms = &.{.{ .is_descending = is_descending }},
            .keys = &.{},
            .limits = .{ .lower = case[0], .upper = case[1] },
        });
    };
}

test "index_search: limits hold for each value of the columns before them" {
    const a: Expression = .{ .constant = .{ .text = "a" } };
    const b: Expression = .{ .constant = .{ .text = "b" } };
    const keys: []const Key = &.{keyOfList(&.{ integer(4), integer(1), integer(3) })};
    const terms: []const Term = &.{ .{}, .{ .is_descending = true } };
    for ([_]struct { Limits, []const Range }{
        .{ .{ .lower = &.{limitOf(a, false)}, .upper = &.{} }, &.{.{ .first = 3, .last = 3 }} },
        .{ .{ .lower = &.{limitOf(a, true)}, .upper = &.{} }, &.{ .{ .first = 3, .last = 3 }, .{ .first = 8, .last = 9 } } },
        .{ .{ .lower = &.{}, .upper = &.{limitOf(b, false)} }, &.{.{ .first = 8, .last = 9 }} },
        .{ .{ .lower = &.{limitOf(a, true)}, .upper = &.{limitOf(b, false)} }, &.{.{ .first = 8, .last = 9 }} },
        .{ .{ .lower = &.{limitOf(b, false)}, .upper = &.{} }, &.{} },
    }, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        try expectFound(case[1], &two_columns, .{ .root_page = 2, .key_len = 2, .terms = terms, .keys = keys, .limits = case[0] });
    }

    // With too many pairs of values, the second column is left out, and then the third one is not sorted. Its limit would leave out every item.
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const many = try arena_state.allocator().alloc(Expression, Search.min_steps);
    for (many, 0..) |*value, i| value.* = .{ .constant = .{ .integer = @intCast(i) } };
    const limits: Limits = .{ .lower = &.{limitOf(.{ .constant = .{ .blob = "" } }, true)}, .upper = &.{} };
    try expectFound(&.{ .{ .first = 3, .last = 3 }, .{ .first = 8, .last = 9 } }, &two_columns, .{ .root_page = 2, .key_len = 2, .terms = &.{ .{}, .{ .is_descending = true }, .{} }, .keys = &.{ keys[0], keyOfList(many) }, .limits = limits });
}

test "index_search: with too many pairs of values, only the first columns are looked for, and with too many values, none" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const many = try arena_state.allocator().alloc(Expression, Search.min_steps + 1);
    for (many, 0..) |*value, i| value.* = .{ .constant = .{ .integer = @intCast(i) } };
    const few: []const Expression = &.{ integer(1), integer(2), integer(3) };
    for ([_]struct { []const Key, ?[]const Range }{
        // The second column is never an integer, so with both of them there would be no item.
        .{ &.{ keyOfList(few), keyOfList(many[0 .. many.len / 2]) }, &.{ .{ .first = 1, .last = 3 }, .{ .first = 9, .last = 9 } } },
        .{ &.{ keyOfList(few), keyOfList(many[0..1000]) }, &.{} },
        .{ &.{keyOfList(many)}, null },
    }, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        var fixture: tree_fixture.Fixture = undefined;
        try fixture.init(&two_columns, .{});
        defer fixture.deinit();
        var budget: evaluate.Budget = .{ .gpa = testing.allocator };
        var memory: evaluate.Memory = .init(&budget);
        defer memory.deinit();
        const terms: []const Term = &.{ .{}, .{ .is_descending = true } };
        const search: Search = .{ .root_page = 2, .key_len = 2, .terms = terms[0..case[0].len], .keys = case[0] };
        const found = try search.find(testing.allocator, &memory, &fixture.pager, tree_fixture.test_usable_size);
        defer if (found) |ranges| testing.allocator.free(ranges);
        try testing.expectEqualDeep(case[1], found);
    }
}
