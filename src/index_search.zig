//! Finds which rows of a table can meet the conditions of a `WHERE` with one of its indexes, so that only these are read. A `WITHOUT ROWID`
//! table is stored as the index of its primary key, so it can be searched in the same way.
//!
//! A condition can be used if it compares a column with something that needs no value of the row: with `=`, `IS`, `IN`, `<`, `<=`, `>`, `>=`, or
//! `BETWEEN`, or with `IS NULL`. As in sqlite3, a `+` before the column makes it another expression. The items of an index are sorted by the values that its columns have in the
//! table, and with its own collations. So the comparison has to use the same collation, and may not convert the value of the column first, as
//! `s = CAST(5 AS INT)` does for a column with the type `TEXT`.
//!
//! With `=` and `IS`, the column can also be compared with a value of the tables that are read before, as in `a.k = b.k`. Then `Search.needs_row` is set, and the index is searched again for each of their
//! rows. Everything else counts as no constant if it has a value of any table.
//!
//! The conditions have to settle the first columns of the index with `=`, `IS`, or `IN`, without a gap. After these, one more column can have limits: `<` and the
//! others. That can also be the first column. Of several indexes, the one with the most settled columns is used. The limits matter only between those that
//! have as many. Before these comes an index that is searched for a value of another table, because what a constant finds is read again for each row of that one.
//!
//! All limits of a column count, and the closest one for each end is used. NULL is in no range. The two ends of a `BETWEEN` are two limits, and it can be that only
//! one of them can be used, as in `c BETWEEN 'a' COLLATE BINARY AND 'b'`.
//!
//! An index only tells which rows are worth reading. All conditions are still computed for these, also those that were used here. The rowids
//! are all collected before the first row of the table is read, and are in ascending order. So the rows are read in the order of the table, as
//! without an index, and no page of the index is borrowed while they are.
//!
//! The items of an index of a `WITHOUT ROWID` table end with the primary key in the place of the rowid. These keys are collected and sorted in the same
//! way, and each one is looked for in the table. The primary key itself needs no other tree. The places to read in the table are visited in its order, so
//! nothing is collected. If the conditions settle the whole primary key, there is at most one row for each value, so no other index is
//! used. If they only limit its first column, another index is used only for an `=`, `IS`, or `IN`.
//!
//! If the items have every column that the statement needs, the table is not read at all. Then it is collected where the items are, and they are read again in the order
//! that their rows have in the table. So the answer is the same, and a long value is read only if it is needed. Of several indexes that are as good, one like that is used.
//!
//! An index can also give the rows in the order that an `ORDER BY` asks for, or the one with the smallest or largest value of a column first. Then its items are read one by one,
//! from either end, and not collected. That is so if each term is a column of the index, with the same collation and without a gap, and all directions are those of
//! the index or all are the other way round. A column that the conditions settle to one value can be anywhere in between, because it changes no order.
//! If the conditions are looked for in an index, only that one or one that is as good for them is used.
//!
//! If that would be no gain or is in doubt, the answer is that any row can meet the conditions. This is so if one of the values is refused when it is computed, and
//! if there are about as many items to read as the file has pages, or if their primary keys are too long to collect.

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
    /// The column is equal to one of these. None of them needs a value of the row that is looked for.
    values: []const Expression,
    /// What is done with each of them before it is compared. The value of the column stays the same.
    conversion: evaluate.Rule.Conversion,
    /// Whether NULL is equal to NULL here. Otherwise it is equal to nothing.
    matches_null: bool,
    /// Whether the only one of `values` needs a value of the tables before this one. So it is another one for each of their rows.
    needs_row: bool = false,

    /// Computes the values. They are converted, different from each other, and in ascending order. `row` is as for `Search.start`.
    fn compute(self: Key, memory: *evaluate.Memory, row: []const Value, collation: Collation) evaluate.Error![]Value {
        var computed: std.ArrayList(Value) = try .initCapacity(memory.uncounted(), self.values.len);
        for (self.values) |*expression| {
            const value = try computeValue(memory, expression, row, self.conversion);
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

/// Computes the value for `row`, and converts it as a comparison with this conversion does. The result can point into `expression`, `row`, and `memory`.
pub fn computeValue(memory: *evaluate.Memory, expression: *const Expression, row: []const Value, conversion: evaluate.Rule.Conversion) evaluate.Error!Value {
    const value = try evaluate.evaluate(memory, expression, row);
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
    /// What the column is less than, or equal to.
    upper: []const Limit,

    /// Every value but NULL.
    const not_null: Limits = .{ .lower = &.{}, .upper = &.{} };

    /// One side of a comparison.
    pub const Limit = struct {
        /// It needs no value of any table.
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
            const value = try computeValue(memory, &limit.value, &.{}, limit.conversion);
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
    /// What the conditions say about the column after those of `keys`. null if that is nothing. If neither end has a limit, only NULL is left out.
    limits: ?Limits = null,
    target: Target = .rowid,
    /// Whether one of `keys` needs a value of the tables before this one. Otherwise the same items are found every time.
    needs_row: bool = false,
    /// The most steps that are worth it, however large the file is. Each can take 16 bytes as long as the rows are read.
    max_steps: usize = max_steps_of_all,
    /// How to read the rows from the items alone. null if something is needed that they do not have, or if `target` is `row`.
    cover: ?Cover = null,

    /// Where the columns of the table are in an item.
    pub const Cover = struct {
        /// For each of `Definition.record_columns`, which value of the item it is. null if it has none.
        positions: []const ?usize,
        /// How many values an item has.
        value_count: usize,

        /// Whether an item has all of these, which are indexes in `Definition.columns`.
        fn hasAll(self: *const Cover, definition: *const Definition, columns: []const usize) bool {
            for (columns) |wanted| {
                // Like `scan.TableNeeds`, this takes the first place if the primary key has a column twice.
                const at = std.mem.findScalar(usize, definition.record_columns, wanted) orelse return false;
                if (self.positions[at] == null) return false;
            }
            return true;
        }
    };

    /// What the items tell about the rows that they belong to.
    pub const Target = union(enum) {
        /// The rowid is their last value.
        rowid,
        /// They are the rows, because this is the primary key of a `WITHOUT ROWID` table.
        row,
        /// They have the primary key of a `WITHOUT ROWID` table.
        primary_key: PrimaryKey,
    };

    /// How to find the row of an item in a `WITHOUT ROWID` table.
    pub const PrimaryKey = struct {
        /// How the table is sorted by each column of the primary key.
        terms: []const Term,
        /// For each value of an item, which of these columns it is. null if it is none, or if another value is the same.
        places: []const ?usize,
    };

    /// Every file can take this many steps. One with many rows on a page needs more of them than it has pages.
    const min_steps = 4096;
    /// So that the memory for the rowids has a limit. All tables of a statement share this.
    const max_steps_of_all = 1 << 20;
    /// How many bytes the primary keys that are collected can take for each of these steps.
    const max_key_len = 256;

    /// Computes the values to look for. Returns null if the index should not be used. They stay in `memory`, and the result points to them and into `row`, so it can be used
    /// until one of these changes. `row` has the values of the tables before this one, and is used only if `needs_row`. If `is_backward`, the items come from the last one to the first.
    pub fn start(self: *const Search, memory: *evaluate.Memory, pager: *const Pager, row: []const Value, is_backward: bool) Allocator.Error!?Items {
        const arena = memory.uncounted();
        // All of them are computed first, because one that is refused counts even if another one leaves no rows.
        var lists = try arena.alloc([]const Value, self.keys.len);
        for (lists, self.keys, self.terms[0..self.keys.len]) |*list, key, term| {
            const values = key.compute(memory, row, term.collation) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                else => return null,
            };
            if (term.is_descending != is_backward) std.mem.reverse(Value, values);
            list.* = values;
        }
        var ends: Limits.Ends = .{ .lower = null, .upper = null };
        var is_empty = false;
        if (self.limits) |*limits| {
            const computed = limits.compute(memory, self.terms[self.keys.len].collation) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                else => return null,
            };
            if (computed) |found| ends = found else is_empty = true;
        }
        for (lists) |list| is_empty = is_empty or list.len == 0;

        // There is one search for each way to take a value from every list. The other conditions are computed for the rows anyway, so if that is too
        // much, the last columns can be left out.
        const limit = std.math.clamp(pager.page_count, min_steps, self.max_steps);
        if (!is_empty) {
            while (lists.len > 1 and countSearches(lists) > limit) lists.len -= 1;
            if (countSearches(lists) > limit) return null;
        }
        const places = try arena.alloc(usize, lists.len);
        @memset(places, 0);
        return .{ .walk = try .init(arena, self, lists.len, ends), .lists = lists, .places = places, .step_limit = limit, .state = if (is_empty) .end else .start, .is_empty = is_empty, .is_backward = is_backward };
    }

    /// Returns the rowids in the items that have the values of `keys` and are within `limits`, in the form of `rowid_range.Set.ranges`. Each of them has to be one of a row.
    /// Returns null if the index should not be used. `gpa` owns the result, and the rowids do not count for the budget of `memory`. Some values stay in `memory`.
    /// `row` is as for `start`. Can be called only if `target` is `rowid`.
    pub fn find(self: *const Search, gpa: Allocator, memory: *evaluate.Memory, pager: *Pager, usable_size: u32, row: []const Value) index_cursor.Error!?[]const Range {
        std.debug.assert(self.target == .rowid);
        var items = try self.start(memory, pager, row, false) orelse return null;
        var cursor: IndexCursor = .init(pager, usable_size, self.root_page);
        defer cursor.deinit();
        var found: std.ArrayList(Range) = .empty;
        defer found.deinit(gpa);
        while (try items.next(&cursor)) {
            if (!try items.takeStep(&cursor)) return null;
            const rowid = try cursor.readRowid(self.key_len);
            try found.append(gpa, .{ .first = rowid, .last = rowid });
        }
        return try rowid_range.merge(gpa, &found);
    }

    /// Like `find`, but for an index of a `WITHOUT ROWID` table, so `target` has to be `primary_key`. Call `FoundKeys.deinit` when done with the result.
    pub fn findKeys(self: *const Search, gpa: Allocator, memory: *evaluate.Memory, pager: *Pager, usable_size: u32, row: []const Value) index_cursor.Error!?FoundKeys {
        const primary_key = &self.target.primary_key;
        const column_count = primary_key.terms.len;
        var items = try self.start(memory, pager, row, false) orelse return null;
        var cursor: IndexCursor = .init(pager, usable_size, self.root_page);
        defer cursor.deinit();
        var found: FoundKeys = .{ .arena = .init(gpa), .terms = primary_key.terms };
        errdefer found.deinit();
        var held: usize = 0;
        while (try items.next(&cursor)) {
            held +|= @sizeOf(FoundKeys.Found) + column_count * @sizeOf(Value) +| try cursor.contentLen();
            if (!try items.takeStep(&cursor) or held > items.step_limit * max_key_len) {
                found.deinit();
                return null;
            }
            const values = try found.arena.allocator().alloc(Value, column_count);
            try cursor.readValues(found.arena.allocator(), primary_key.places, values);
            try found.keys.append(gpa, .{ .values = values, .place = cursor.itemPlace() });
        }
        found.sort();
        return found;
    }

    /// Like `find` or `findKeys`, but tells where the items are, in the order that their rows have in the table. `gpa` owns the result. Can be called only
    /// if there is a `cover`.
    pub fn findItems(self: *const Search, gpa: Allocator, memory: *evaluate.Memory, pager: *Pager, usable_size: u32, row: []const Value) index_cursor.Error!?[]const FoundItem {
        switch (self.target) {
            .row => unreachable, // The items are the table.
            .primary_key => {
                var found = try self.findKeys(gpa, memory, pager, usable_size, row) orelse return null;
                defer found.deinit();
                const list = try gpa.alloc(FoundItem, found.keys.items.len);
                for (list, found.keys.items) |*item, key| item.* = .{ .rowid = 0, .place = key.place };
                return list;
            },
            .rowid => {},
        }
        var items = try self.start(memory, pager, row, false) orelse return null;
        var cursor: IndexCursor = .init(pager, usable_size, self.root_page);
        defer cursor.deinit();
        var found: std.ArrayList(FoundItem) = .empty;
        defer found.deinit(gpa);
        while (try items.next(&cursor)) {
            if (!try items.takeStep(&cursor)) return null;
            try found.append(gpa, .{ .rowid = try cursor.readRowid(self.key_len), .place = cursor.itemPlace() });
        }
        std.mem.sortUnstable(FoundItem, found.items, {}, struct {
            fn isBefore(_: void, a: FoundItem, b: FoundItem) bool {
                return a.rowid < b.rowid;
            }
        }.isBefore);
        // Only in a broken index, a row has two items.
        var len: usize = 0;
        for (found.items) |item| {
            if (len > 0 and found.items[len - 1].rowid == item.rowid) continue;
            found.items[len] = item;
            len += 1;
        }
        found.shrinkRetainingCapacity(len);
        return try found.toOwnedSlice(gpa);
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

        /// Moves to the first item, or to one after the last if there is none. Returns false if there is no such item either.
        fn seekFirst(self: *const ItemWalk, cursor: *IndexCursor) index_cursor.Error!bool {
            return cursor.seek(self.terms, self.start, self.start_bound);
        }

        /// The same from the other end: moves to the last item, or to one before the first.
        fn seekLast(self: *const ItemWalk, cursor: *IndexCursor) index_cursor.Error!bool {
            // Without a value to look for, the last item is that of the whole index.
            if (self.stop.len == 0) return cursor.last();
            return if (try cursor.seek(self.terms, self.stop, self.stop_bound orelse .after)) cursor.previous() else cursor.last();
        }

        /// Whether the item of `cursor`, which is not after the last one, is one of them.
        fn isAtOrAfterFirst(self: *const ItemWalk, cursor: *const IndexCursor) index_cursor.Error!bool {
            return !try cursor.isBefore(self.terms, self.start, self.start_bound);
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
};

/// The items that a `Search` finds, one by one. They come in the order of the index, or its reverse, and each comes once.
pub const Items = struct {
    walk: Search.ItemWalk,
    is_backward: bool,
    /// The values of each settled column, in the order in which the items come.
    lists: []const []const Value,
    /// Which value of each list is looked for.
    places: []usize,
    /// How many steps are worth it. A search, an item, and an overflow page of one are a step each.
    step_limit: usize,
    step_count: usize = 0,
    search_count: usize = 0,
    /// How many leaves all searches but the last one read.
    leaf_count: u64 = 0,
    state: enum {
        start,
        /// The cursor is at an item that was found.
        item,
        end,
    },
    /// Whether it is known from the values that there is no item.
    is_empty: bool,

    /// Goes back to before the first item.
    pub fn restart(self: *Items) void {
        @memset(self.places, 0);
        self.step_count = 0;
        self.search_count = 0;
        self.leaf_count = 0;
        self.state = if (self.is_empty) .end else .start;
    }

    /// Moves `cursor`, which is one of the index and is moved by nothing else, to the next item. Returns false when there are no more.
    pub fn next(self: *Items, cursor: *IndexCursor) index_cursor.Error!bool {
        var is_at_item = switch (self.state) {
            .start => false,
            .item => try if (self.is_backward) cursor.previous() else cursor.next(),
            .end => return false,
        };
        while (!is_at_item or !try if (self.is_backward) self.walk.isAtOrAfterFirst(cursor) else self.walk.isWithin(cursor)) {
            if (self.search_count > 0 and !self.advance()) {
                self.state = .end;
                // It can be at an item after the last one.
                cursor.path.reset(.none);
                return false;
            }
            // Two searches can only share the leaves at their ends, unless several pages of a broken tree point to the same one.
            // Before the first search, the cursor can still have the count of what it was used for before.
            if (self.search_count > 0) self.leaf_count += cursor.path.leaves_read;
            if (self.leaf_count > @as(u64, cursor.path.pager.page_count) + 2 * self.search_count) return error.Corrupt;
            for (self.walk.start[0..self.lists.len], self.walk.stop[0..self.lists.len], self.lists, self.places) |*start, *stop, list, place| {
                start.* = list[place];
                stop.* = list[place];
            }
            self.search_count += 1;
            is_at_item = try if (self.is_backward) self.walk.seekLast(cursor) else self.walk.seekFirst(cursor);
        }
        self.state = .item;
        return true;
    }

    /// Counts the item of `cursor`, which `next` just found. Returns false if there were too many steps.
    fn takeStep(self: *Items, cursor: *const IndexCursor) index_cursor.Error!bool {
        self.step_count +|= 1 +| try cursor.overflowPageCount();
        return self.search_count +| self.step_count <= self.step_limit;
    }

    /// Goes to the next way to take a value from every list. Returns false after the last one.
    fn advance(self: *Items) bool {
        var i = self.places.len;
        while (i > 0) {
            i -= 1;
            self.places[i] += 1;
            if (self.places[i] < self.lists[i].len) return true;
            self.places[i] = 0;
        }
        return false;
    }
};

/// An item that stands for its row, because nothing else of the row is needed.
pub const FoundItem = struct {
    /// 0 if the table has no rowids.
    rowid: i64,
    place: index_cursor.ItemPlace,
};

/// Primary keys of rows of a `WITHOUT ROWID` table, in the order of the table.
pub const FoundKeys = struct {
    /// Owns the values.
    arena: std.heap.ArenaAllocator,
    /// How the table is sorted by each value of a key.
    terms: []const Term,
    keys: std.ArrayList(Found) = .empty,
    /// How many of `keys` were looked for.
    used_count: usize = 0,

    const Found = struct {
        values: []const Value,
        /// Where the item is that the key comes from.
        place: index_cursor.ItemPlace,
    };

    /// Frees all memory.
    pub fn deinit(self: *FoundKeys) void {
        self.keys.deinit(self.arena.child_allocator);
        self.arena.deinit();
        self.* = undefined;
    }

    /// Goes back to before the first key.
    pub fn restart(self: *FoundKeys) void {
        self.used_count = 0;
    }

    /// Also leaves out keys that are there more than once.
    fn sort(self: *FoundKeys) void {
        const keys = self.keys.items;
        std.mem.sortUnstable(FoundKeys.Found, keys, self.terms, struct {
            fn isBefore(terms: []const Term, a: FoundKeys.Found, b: FoundKeys.Found) bool {
                return orderKeys(terms, a.values, b.values) == .lt;
            }
        }.isBefore);
        var len: usize = 0;
        for (keys) |key| {
            if (len > 0 and orderKeys(self.terms, keys[len - 1].values, key.values) == .eq) continue;
            keys[len] = key;
            len += 1;
        }
        self.keys.shrinkRetainingCapacity(len);
    }

    fn orderKeys(terms: []const Term, a: []const Value, b: []const Value) std.math.Order {
        for (terms, a, b) |term, x, y| {
            const by_value = orderValues(x, y, term.collation);
            if (by_value != .eq) return if (term.is_descending) by_value.invert() else by_value;
        }
        return .eq;
    }

    /// Moves `cursor`, which is one of the table, to the row with the next key. Returns false when there are no more keys. If there is no
    /// such row, the file is corrupt.
    pub fn next(self: *FoundKeys, cursor: *IndexCursor) index_cursor.Error!bool {
        if (self.used_count == self.keys.items.len) return false;
        const key = self.keys.items[self.used_count].values;
        self.used_count += 1;
        try seekRow(cursor, self.terms, key);
        return true;
    }
};

/// Moves `cursor`, which is one of a `WITHOUT ROWID` table, to the row with this primary key. If there is none, the file is corrupt.
fn seekRow(cursor: *IndexCursor, terms: []const Term, key: []const Value) index_cursor.Error!void {
    if (!try cursor.seek(terms, key, .first) or !try cursor.startsWith(terms, key)) return error.Corrupt;
}

/// An order that the rows of a table are wanted in.
pub const Order = struct {
    /// There is at least one.
    terms: []const OrderTerm,
    /// Whether the rows with NULL in the column of the first term, which is the only one then, are not wanted.
    skips_null: bool = false,
};

/// One term of an `Order`.
pub const OrderTerm = struct {
    source: union(enum) {
        rowid,
        /// An index in `Definition.columns`.
        column: usize,
    },
    collation: Collation,
    is_descending: bool,

    /// `collation` is the one that the values of `expression` are compared with. Returns null if it is not only a column of the first table, with at most
    /// a `COLLATE` around it.
    pub fn of(expression: *const Resolved, collation: Collation, is_descending: bool) ?OrderTerm {
        if (rowid_range.isRowid(expression, 0)) return .{ .source = .rowid, .collation = collation, .is_descending = is_descending };
        const column = columnOf(expression, 0) orelse return null;
        return .{ .source = .{ .column = column }, .collation = collation, .is_descending = is_descending };
    }

    /// Whether the items of an index that are sorted by `column` are sorted by this, in one direction or the other.
    fn isOf(self: OrderTerm, column: create_table.IndexColumn, definition: *const Definition) bool {
        switch (column.source) {
            .expression => return false,
            .rowid => return self.source == .rowid,
            .column => |index| {
                if (index == definition.rowid_alias) return self.source == .rowid;
                if (self.source != .column or self.source.column != index) return false;
            },
        }
        return self.collation == Collation.parse(column.collation) catch return false;
    }
};

/// An index whose items come in an `Order`. `Finder.chooseOrdered` makes it.
pub const Ordered = struct {
    /// Finds all rows that can meet the conditions. Without `Search.keys` and `Search.limits`, that is every row. Its `cover` is not set.
    search: Search,
    /// Whether the order is that of the items from the last to the first.
    is_backward: bool,
    /// Where the columns are that the items have.
    cover: Search.Cover,
    /// Whether nothing is needed from the table besides the items. This is so too if they are the rows.
    has_all: bool,

    /// Moves `table` to the row of the item that `cursor` is at, if that has no rowid. The values stay in `arena`.
    pub fn seekRowOf(self: *const Ordered, arena: Allocator, cursor: *const IndexCursor, table: *IndexCursor) index_cursor.Error!void {
        const primary_key = &self.search.target.primary_key;
        const key = try arena.alloc(Value, primary_key.terms.len);
        try cursor.readValues(arena, primary_key.places, key);
        try seekRow(table, primary_key.terms, key);
    }
};

/// The index in `Definition.columns`, if the expression is only a column of the table with this index in `Query.tables`, and not its rowid, with at most a `COLLATE` around it.
fn columnOf(expression: *const Resolved, table: usize) ?usize {
    const inner = resolve.withoutCollate(expression);
    if (inner.* != .name or inner.name != .column or inner.name.column.table != table) return null;
    return inner.name.column.index;
}

/// A comparison of a column with something that needs no value of its row, with `=` or `IS`.
pub const Equality = struct {
    /// The column, with at most a `COLLATE` around it.
    operand: *const Resolved,
    /// The place of its value.
    place: usize,
    /// The other side.
    value: *const Expression,
    rule: evaluate.Rule,
    /// Whether NULL is equal to NULL here. Otherwise it is equal to nothing.
    matches_null: bool,
    /// Whether `value` needs a value of another table.
    needs_row: bool,

    /// Returns null if `binary`, an `=` or `IS`, is no such comparison for the table with the index `table`. The other arguments are as for `Finder.add`.
    pub fn of(table: usize, binary: *const Resolved.Binary, prepared: *const Expression, sources: []const evaluate.Source, uses: []const usize) ?Equality {
        // `n IS TRUE` and `n IS NULL` are no comparisons.
        if (prepared.* != .comparison) return null;
        const comparison = &prepared.comparison;
        const is_left = columnOf(binary.left, table) != null;
        if (!is_left and columnOf(binary.right, table) == null) return null;
        // The column itself is the first or the last of `uses`.
        const others = if (is_left) uses[1..] else uses[0 .. uses.len - 1];
        for (others) |place| if (sources[place].table() == table) return null;
        return .{
            .operand = if (is_left) binary.left else binary.right,
            .place = if (is_left) uses[0] else uses[uses.len - 1],
            .value = if (is_left) comparison.right else comparison.left,
            .rule = comparison.rule,
            .matches_null = comparison.operator == .is,
            .needs_row = others.len > 0,
        };
    }

    /// The same for any condition.
    pub fn ofCondition(table: usize, condition: *const Resolved, prepared: *const Expression, sources: []const evaluate.Source, uses: []const usize) ?Equality {
        const inner = resolve.withoutCollate(condition);
        if (inner.* != .binary or (inner.binary.operator != .equal and inner.binary.operator != .is)) return null;
        return of(table, &inner.binary, prepared, sources, uses);
    }
};

/// Takes the conditions of a statement on one of its tables, and finds the index for them.
pub const Finder = struct {
    arena: Allocator,
    /// The index of the table in `Query.tables`.
    table: usize,
    /// Those of all tables.
    definitions: []const *const Definition,
    /// The one of this table.
    definition: *const Definition,
    /// The value of each variable of the statement.
    variables: []const Value,
    indexes: []const Index,
    /// What the conditions say about each column of the table. null if that is nothing. Empty if there are no indexes.
    columns: []?*Known,

    const Known = struct {
        /// For `IS NULL`, which compares with no collation.
        null_key: ?Key = null,
        by_collation: std.EnumArray(Collation, ?Key) = .initFill(null),
        lower: std.EnumArray(Collation, std.ArrayList(Limits.Limit)) = .initFill(.empty),
        upper: std.EnumArray(Collation, std.ArrayList(Limits.Limit)) = .initFill(.empty),
    };

    /// Which end of a range a limit is.
    const Side = enum { lower, upper };

    /// `indexes` are those that can be used of the table with the index `table` in `definitions`. Each of them can still have `Index.is_usable` as false. If the table has
    /// no rowids, the first one is its primary key.
    pub fn init(arena: Allocator, definitions: []const *const Definition, table: usize, variables: []const Value, indexes: []const Index) Allocator.Error!Finder {
        const definition = definitions[table];
        const columns = try arena.alloc(?*Known, if (indexes.len > 0) definition.columns.len else 0);
        @memset(columns, null);
        return .{ .arena = arena, .table = table, .definitions = definitions, .definition = definition, .variables = variables, .indexes = indexes, .columns = columns };
    }

    /// Takes one of the conditions between the outer `AND`s, which decides about the rows of the table. `prepared` was made from it. `uses` are the places that it needs, in the
    /// order in which they are written and each as often. `sources` are those of all places. The other tables that it needs count as read before this one.
    pub fn add(self: *Finder, condition: *const Resolved, prepared: *const Expression, sources: []const evaluate.Source, uses: []const usize) Allocator.Error!void {
        if (self.columns.len == 0) return;
        const inner = resolve.withoutCollate(condition);
        if (inner.* == .between) return self.addBetween(&inner.between, &prepared.between, uses.len == 1);
        if (inner.* == .binary and (inner.binary.operator == .equal or inner.binary.operator == .is)) return self.addEqual(&inner.binary, prepared, sources, uses);
        // If the column is the only value of a row, everything else is a constant.
        if (uses.len != 1) return;
        switch (inner.*) {
            .unary => |*unary| if (unary.operator == .is_null) try self.addNull(unary.operand),
            .binary => |*binary| switch (binary.operator) {
                .less, .less_equal, .greater, .greater_equal => try self.addComparison(binary, &prepared.comparison),
                else => {},
            },
            .in => |*in| if (prepared.* == .in) try self.addValues(in.value, .{
                .values = prepared.in.items,
                .conversion = prepared.in.rule.conversion,
                .matches_null = false,
            }, prepared.in.rule.collation),
            else => {},
        }
    }

    /// Takes a comparison with `=` or `IS`.
    fn addEqual(self: *Finder, binary: *const Resolved.Binary, prepared: *const Expression, sources: []const evaluate.Source, uses: []const usize) Allocator.Error!void {
        switch (prepared.*) {
            .null_test => if (uses.len == 1) try self.addNull(binary.left),
            .comparison => if (Equality.of(self.table, binary, prepared, sources, uses)) |equality| try self.addValues(equality.operand, .{
                .values = try self.arena.dupe(Expression, equality.value[0..1]),
                .conversion = equality.rule.conversion,
                .matches_null = equality.matches_null,
                .needs_row = equality.needs_row,
            }, equality.rule.collation),
            // `n IS TRUE` is no comparison.
            else => {},
        }
    }

    /// Whether an index could be searched if this was the only condition. The arguments are those of `add`. Forgets all conditions that were added.
    pub fn finds(self: *Finder, condition: *const Resolved, prepared: *const Expression, sources: []const evaluate.Source, uses: []const usize) Allocator.Error!bool {
        @memset(self.columns, null);
        defer @memset(self.columns, null);
        try self.add(condition, prepared, sources, uses);
        for (self.indexes) |*index| if (index.is_usable and try self.searchOf(index) != null) return true;
        return false;
    }

    /// What is known of the column with this index in `Definition.columns`.
    fn known(self: *const Finder, column: usize) Allocator.Error!*Known {
        const slot = &self.columns[column];
        if (slot.* == null) {
            slot.* = try self.arena.create(Known);
            slot.*.?.* = .{};
        }
        return slot.*.?;
    }

    fn addNull(self: *Finder, operand: *const Resolved) Allocator.Error!void {
        const column = columnOf(operand, self.table) orelse return;
        (try self.known(column)).null_key = .{ .values = &.{.{ .constant = .null }}, .conversion = .none, .matches_null = true };
    }

    fn addValues(self: *Finder, operand: *const Resolved, key: Key, collation: Collation) Allocator.Error!void {
        const column = columnOf(operand, self.table) orelse return;
        if (!keepsValues(self.definition.columns[column].affinity, key.conversion)) return;
        const slot = (try self.known(column)).by_collation.getPtr(collation);
        // Otherwise, the first condition is as good as any.
        if (slot.*) |other| if (rank(key) >= rank(other)) return;
        slot.* = key;
    }

    /// One value is better than a list, and a constant is better than a value that has to be looked for again for each row of the tables before. The best one is 0.
    fn rank(key: Key) u2 {
        return if (key.values.len > 1) 2 else @intFromBool(key.needs_row);
    }

    /// Takes a comparison with `<`, `<=`, `>`, or `>=`. At most one side is a column.
    fn addComparison(self: *Finder, binary: *const Resolved.Binary, comparison: *const Expression.Compared) Allocator.Error!void {
        const is_left = columnOf(binary.left, self.table) != null;
        const is_less = comparison.operator == .less or comparison.operator == .less_equal;
        try self.addLimit(if (is_left) binary.left else binary.right, if (is_less == is_left) .upper else .lower, .{
            .value = (if (is_left) comparison.right else comparison.left).*,
            .conversion = comparison.rule.conversion,
            .is_inclusive = comparison.operator == .less_equal or comparison.operator == .greater_equal,
        }, comparison.rule.collation);
    }

    /// Takes each end that needs no value of any table. If `needs_one_value`, that is so for both if the value is a column.
    fn addBetween(self: *Finder, between: *const Resolved.Between, prepared: *const Expression.Between, needs_one_value: bool) Allocator.Error!void {
        if (columnOf(between.value, self.table) == null) return;
        if (needs_one_value or try self.isConstant(between.lower)) {
            try self.addLimit(between.value, .lower, .{ .value = prepared.lower.*, .conversion = prepared.lower_rule.conversion, .is_inclusive = true }, prepared.lower_rule.collation);
        }
        if (needs_one_value or try self.isConstant(between.upper)) {
            try self.addLimit(between.value, .upper, .{ .value = prepared.upper.*, .conversion = prepared.upper_rule.conversion, .is_inclusive = true }, prepared.upper_rule.collation);
        }
    }

    fn isConstant(self: *const Finder, resolved: *const Resolved) Allocator.Error!bool {
        var preparer: evaluate.Preparer = .{ .arena = self.arena, .definitions = self.definitions, .variables = self.variables };
        _ = preparer.prepare(resolved) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            // The whole condition was not refused, so this is in a part of it whose value does not matter.
            else => return false,
        };
        return preparer.columns.items.len == 0;
    }

    fn addLimit(self: *Finder, operand: *const Resolved, side: Side, limit: Limits.Limit, collation: Collation) Allocator.Error!void {
        const column = columnOf(operand, self.table) orelse return;
        if (!keepsValues(self.definition.columns[column].affinity, limit.conversion)) return;
        const found = try self.known(column);
        const limits = switch (side) {
            .lower => found.lower.getPtr(collation),
            .upper => found.upper.getPtr(collation),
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

    /// Returns null if no index helps with the conditions that were added. `needed` has the index in `Definition.columns` of every column that the statement
    /// needs, besides the rowid.
    pub fn choose(self: *const Finder, needed: []const usize) Allocator.Error!?Search {
        if (self.columns.len == 0) return null;
        var best: ?Search = null;
        var best_index: *const Index = undefined;
        for (self.indexes, 0..) |*index, i| {
            if (!index.is_usable) continue;
            var found = try self.searchOf(index) orelse continue;
            if (self.definition.without_rowid and i == 0) {
                found.target = .row;
                // There is at most one row for each way to take the values.
                if (found.keys.len == index.key.len) return found;
            } else {
                const cover = try self.coverOf(index);
                if (cover.hasAll(self.definition, needed)) found.cover = cover;
            }
            if (best) |*other| {
                // The primary key needs no other tree than that of the table, so it comes before a range in an index.
                if (other.target == .row and found.keys.len == 0) continue;
                const needs_no_table = found.cover != null and other.cover == null and other.target != .row and !isBetter(other, &found);
                if (!isBetter(&found, other) and !needs_no_table) continue;
            }
            best = found;
            best_index = index;
        }
        if (best) |*search| if (self.definition.without_rowid and search.target != .row) {
            search.target = .{ .primary_key = try self.primaryKeyIn(best_index) };
        };
        return best;
    }

    /// Finds an index that gives the rows in this order. `used` is what `choose` returned for the same `needed`, and then the index has to be as good for the conditions.
    /// One whose items have all that is needed comes first.
    pub fn chooseOrdered(self: *const Finder, order: Order, needed: []const usize, used: ?*const Search) Allocator.Error!?Ordered {
        if (self.columns.len == 0) return null;
        // The table itself is in this order.
        if (used == null and order.terms[0].source == .rowid) return null;
        var best: ?Ordered = null;
        for (self.indexes, 0..) |*index, i| {
            if (!index.is_usable) continue;
            const is_table = self.definition.without_rowid and i == 0;
            var search: Search = .{ .root_page = index.root_page, .key_len = index.key.len, .terms = &.{}, .keys = &.{} };
            if (used) |other| {
                // Nothing needs fewer pages than looking for the rows in the table itself.
                if (other.target == .row and !is_table) continue;
                search = try self.searchOf(index) orelse continue;
                if (isBetter(other, &search)) continue;
            }
            const columns = try index.columns(self.arena);
            // No two rows have the same primary key, so the table is not sorted by its other columns.
            const match = self.matchOrder(order, if (is_table) index.key else columns, used != null) orelse continue;
            if (order.skips_null and !try self.skipNull(&search, index, match.first)) continue;
            const cover = try self.coverOf(index);
            const has_all = is_table or cover.hasAll(self.definition, needed);
            if (best != null and !has_all) continue;
            if (is_table) search.target = .row else if (self.definition.without_rowid) search.target = .{ .primary_key = try self.primaryKeyIn(index) };
            best = .{ .search = search, .is_backward = match.is_backward, .cover = cover, .has_all = has_all };
            if (has_all) break;
        }
        return best;
    }

    const Match = struct {
        is_backward: bool,
        /// Which of the columns the first term is that is not settled. null if all of them are.
        first: ?usize,
    };

    /// `columns` are what the items are sorted by. No two items are the same in all of them. Returns null if the items do not come in this order. If only the order of the items
    /// is asked for, and not which ones are read, `is_searched` is false, and then it is no use that all terms are settled.
    fn matchOrder(self: *const Finder, order: Order, columns: []const create_table.IndexColumn, is_searched: bool) ?Match {
        var match: ?Match = null;
        var at: usize = 0;
        for (order.terms) |term| {
            if (self.isSettled(term)) continue;
            // The same column can be written twice.
            const is_known = for (columns[0..at]) |column| {
                if (term.isOf(column, self.definition)) break true;
            } else false;
            if (is_known) continue;
            while (at < columns.len and self.isOneValue(columns[at])) at += 1;
            // No two rows are left whose order is open.
            if (at == columns.len) break;
            if (!term.isOf(columns[at], self.definition)) return null;
            const is_backward = term.is_descending != columns[at].is_descending;
            if (match) |found| {
                if (found.is_backward != is_backward) return null;
            } else match = .{ .is_backward = is_backward, .first = at };
            at += 1;
            // No two rows have the same rowid either.
            if (term.source == .rowid) break;
        }
        return match orelse if (is_searched) .{ .is_backward = false, .first = null } else null;
    }

    /// Whether the conditions let only one value of the column through, as the term compares it.
    fn isSettled(self: *const Finder, term: OrderTerm) bool {
        return switch (term.source) {
            .rowid => false,
            .column => |index| isSingle(self.keyOfColumn(index, term.collation)),
        };
    }

    /// The same as the index compares it.
    fn isOneValue(self: *const Finder, column: create_table.IndexColumn) bool {
        return isSingle(self.keyOf(&column, Collation.parse(column.collation) catch return false));
    }

    fn isSingle(key: ?Key) bool {
        return if (key) |found| found.values.len == 1 else false;
    }

    /// Makes `search` leave out the items with NULL in the value with this index, which the order is about. Returns false if that cannot be done.
    fn skipNull(self: *const Finder, search: *Search, index: *const Index, place: ?usize) Allocator.Error!bool {
        // With a single value, every row is as good as any other. A list and a limit leave out NULL. The primary key never is NULL, and no rowid is.
        const at = place orelse return true;
        if (at >= index.key.len or at < search.keys.len) return true;
        if (at > search.keys.len) return false;
        if (search.limits != null) return true;
        const column = &index.key[at];
        const term: Term = .{ .collation = Collation.parse(column.collation) catch return false, .is_descending = column.is_descending };
        search.terms = try std.mem.concat(self.arena, Term, &.{ search.terms[0..at], &.{term} });
        search.limits = .not_null;
        return true;
    }

    fn coverOf(self: *const Finder, index: *const Index) Allocator.Error!Search.Cover {
        const columns = try index.columns(self.arena);
        const positions = try self.arena.alloc(?usize, self.definition.record_columns.len);
        for (positions, self.definition.record_columns) |*position, wanted| {
            // Whatever its collation is, the value is stored as it is.
            position.* = for (columns, 0..) |column, i| {
                if (column.source == .column and column.source.column == wanted) break i;
            } else null;
        }
        return .{ .positions = positions, .value_count = columns.len };
    }

    /// Where the items of `index` have the primary key of the table, which has no rowids.
    fn primaryKeyIn(self: *const Finder, index: *const Index) Allocator.Error!Search.PrimaryKey {
        const key = self.indexes[0].key;
        const terms = try self.arena.alloc(Term, key.len);
        const columns = try index.columns(self.arena);
        const places = try self.arena.alloc(?usize, columns.len);
        @memset(places, null);
        for (terms, key, 0..) |*term, column, i| {
            // A usable index has no other collations in its tail.
            term.* = .{ .collation = Collation.parse(column.collation) catch unreachable, .is_descending = column.is_descending };
            const at = for (columns, 0..) |other, place| {
                if (Index.isSameValue(column, other)) break place;
            } else unreachable; // What is not in `Index.key` is in `Index.tail`.
            places[at] = i;
        }
        return .{ .terms = terms, .places = places };
    }

    fn isBetter(a: *const Search, b: *const Search) bool {
        if (a.keys.len != b.keys.len) return a.keys.len > b.keys.len;
        if (countLists(a) != countLists(b)) return countLists(a) < countLists(b);
        // What a constant finds is read again for each row of the tables before.
        if (a.needs_row != b.needs_row) return a.needs_row;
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
        return .{
            .root_page = index.root_page,
            .key_len = index.key.len,
            .terms = terms.items,
            .keys = keys.items,
            .limits = limits,
            .needs_row = for (keys.items) |key| {
                if (key.needs_row) break true;
            } else false,
            .max_steps = Search.max_steps_of_all / self.definitions.len,
        };
    }

    fn isRepeated(before: []const create_table.IndexColumn, column: *const create_table.IndexColumn) bool {
        for (before) |*other| if (std.meta.eql(other.source, column.source)) return true;
        return false;
    }

    fn keyOf(self: *const Finder, column: *const create_table.IndexColumn, collation: Collation) ?Key {
        return switch (column.source) {
            .column => |i| self.keyOfColumn(i, collation),
            .rowid, .expression => null,
        };
    }

    fn keyOfColumn(self: *const Finder, column: usize, collation: Collation) ?Key {
        const found = self.columns[column] orelse return null;
        return found.null_key orelse found.by_collation.get(collation);
    }

    fn limitsOf(self: *const Finder, column: *const create_table.IndexColumn, collation: Collation) ?Limits {
        const found = switch (column.source) {
            .column => |i| self.columns[i] orelse return null,
            .rowid, .expression => return null,
        };
        const limits: Limits = .{ .lower = found.lower.get(collation).items, .upper = found.upper.get(collation).items };
        return if (limits.lower.len > 0 or limits.upper.len > 0) limits else null;
    }
};

/// What a statement on the table `t` is, and a `Finder` that has its conditions.
const Asked = struct {
    definition: *const Definition,
    query: *const resolve.Query,
    preparer: evaluate.Preparer,
    finder: Finder,

    /// `indexes` have the root pages from 1 on. Page 1 is never one of an index.
    fn init(self: *Asked, arena: Allocator, table: []const u8, indexes: []const []const u8, rest: []const u8) !void {
        const parsed = try arena.create(create_table.Parsed);
        parsed.* = (try create_table.parseWithIndexes(arena, table)).?;
        var collector: table_index.Collector = try .init(arena, arena, .{ .schema_format = 4, .page_count = 100 }, .{
            .name = "t",
            .root_page = 2,
            .definition = parsed.definition,
            .automatic_indexes = parsed.automatic_indexes.?,
        });
        for (indexes, 1..) |sql, i| try collector.addCreated(try std.fmt.allocPrint(arena, "i{d}", .{i}), sql, @intCast(i));
        const entry = try arena.create(@import("schema.zig").Entry);
        entry.* = .{ .object = .{ .table = .{ .definition = parsed.definition } }, .name = "t", .table_name = "t", .root_page = 2, .sql = table };
        var reader: @import("sql_select.zig").Reader = .init(arena, try std.fmt.allocPrint(arena, "SELECT a AS z, +a AS p FROM t {s}", .{rest}));
        const select = (try reader.next()).?;
        const query = try arena.create(resolve.Query);
        query.* = try resolve.resolve(arena, &select, entry[0..1]);

        var uses: std.ArrayList(usize) = .empty;
        const definitions = try arena.dupe(*const Definition, &.{&parsed.definition});
        self.* = .{
            .definition = &parsed.definition,
            .query = query,
            .preparer = .{ .arena = arena, .definitions = definitions, .variables = &.{.null}, .uses = &uses },
            .finder = undefined,
        };
        self.finder = try .init(arena, definitions, 0, self.preparer.variables, collector.indexes.items);
        const conditions: @import("conditions.zig").Conditions = try .init(arena, query);
        for (conditions.list.items) |one| {
            uses.clearRetainingCapacity();
            const prepared = try arena.create(Expression);
            prepared.* = (try self.preparer.prepareCondition(one.expression)).expression;
            try self.finder.add(one.expression, prepared, self.preparer.columns.items, uses.items);
        }
        self.preparer.uses = null;
    }
};

/// Writes the index that is chosen for `condition`, with the number of values that it has for each settled column, and the
/// ends of the range after these. `key` is the primary key of a `WITHOUT ROWID` table.
fn chosen(arena: Allocator, table: []const u8, indexes: []const []const u8, condition: []const u8) ![]const u8 {
    var asked: Asked = undefined;
    try asked.init(arena, table, indexes, try std.fmt.allocPrint(arena, "WHERE {s}", .{condition}));
    const finder = &asked.finder;
    const search = try finder.choose(&.{}) orelse return "none";
    var out: std.Io.Writer.Allocating = .init(arena);
    // The root pages count from 1 too.
    if (search.target == .row) try out.writer.writeAll("key:") else try out.writer.print("i{d}:", .{search.root_page});
    try testing.expectEqual(asked.definition.without_rowid, search.target != .rowid);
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

test "index_search: of a table without rowids, the primary key or an index is chosen" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const table = "CREATE TABLE t(a INT, b TEXT, c TEXT COLLATE NOCASE, d, e, PRIMARY KEY(a, b COLLATE nocase DESC, c)) WITHOUT ROWID";
    const indexes = [_][]const u8{
        "CREATE INDEX i1 ON u(a)", // Page 1 and another table.
        "CREATE INDEX i2 ON t(d, e, a)",
        "CREATE INDEX i3 ON t(a, d)",
        "CREATE INDEX i4 ON t(b)",
        "CREATE INDEX i5 ON t(c)",
        "CREATE INDEX i6 ON t(e) WHERE e > 0",
    };
    for ([_][2][]const u8{
        .{ "key: 1", "a = 1" },
        .{ "key: 2", "a IN (1, 2)" },
        .{ "key: lower upper", "a BETWEEN 1 AND 2" },
        .{ "key: 1 1 upper", "a = 1 AND b = 'x' COLLATE nocase AND c < 'x'" },
        .{ "key: 1", "a = 1 AND c = 'x' AND b = 5 COLLATE rtrim" },
        // A comparison with the collation of the column cannot use the order of the key.
        .{ "i4: 1", "b = 'x'" },
        .{ "none", "b = 'x' COLLATE nocase" },
        // The whole key comes before everything else, and a range of it before one of an index.
        .{ "key: 1 2 1", "a = 1 AND b COLLATE nocase IN ('x', 'y') AND c = 'x' AND d = 1 AND e = 2" },
        .{ "i2: 1 1 1", "a = 1 AND d = 1 AND e = 2" },
        .{ "i3: 1 1", "a = 1 AND d = 1" },
        .{ "key: lower", "a > 1 AND d BETWEEN 1 AND 2" },
        .{ "i2: 1", "a > 1 AND d = 1" },
        .{ "i5: 1", "a IN (1, 2) AND c = 'x'" },
        .{ "i5: lower", "c > 'x'" },
        .{ "none", "e = 1" },
        .{ "none", "+a = 1" },
    }) |case| {
        errdefer std.debug.print("WHERE {s}\n", .{case[1]});
        try testing.expectEqualStrings(case[0], try chosen(arena_state.allocator(), table, &indexes, case[1]));
    }
}

/// Writes the index that is chosen for the order of a statement that ends with `rest`, and the direction. `not null` is there if the rows with NULL are left out, and `+ table` if
/// the items do not have all of the columns that are `needed`.
fn chosenOrder(arena: Allocator, table: []const u8, indexes: []const []const u8, rest: []const u8, needed: []const usize, skips_null: bool) ![]const u8 {
    var asked: Asked = undefined;
    try asked.init(arena, table, indexes, rest);
    const terms = try arena.alloc(OrderTerm, asked.query.order_by.len);
    for (terms, asked.query.order_by) |*term, *written| {
        const collation = (try asked.preparer.prepareTerm(&written.expression, true)).collation;
        term.* = OrderTerm.of(&written.expression, collation, written.is_descending) orelse return "none";
    }
    const used = try asked.finder.choose(needed);
    const ordered = try asked.finder.chooseOrdered(.{ .terms = terms, .skips_null = skips_null }, needed, if (used) |*search| search else null) orelse return "none";
    try testing.expectEqual(ordered.search.target == .row, ordered.search.root_page == 2 and asked.definition.without_rowid);
    return std.fmt.allocPrint(arena, "i{d}{s}{s}{s}", .{
        ordered.search.root_page,
        if (ordered.is_backward) " backward" else "",
        if (ordered.search.limits) |limits| (if (limits.lower.len + limits.upper.len == 0) " not null" else " range") else "",
        if (ordered.has_all) "" else " + table",
    });
}

test "index_search: an index is chosen for an order if all terms are its next columns in one direction" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const table = "CREATE TABLE t(id INTEGER PRIMARY KEY, a INT, b TEXT, c TEXT COLLATE NOCASE, r REAL, v)";
    const indexes = [_][]const u8{
        "CREATE INDEX i1 ON u(a)", // Page 1 and another table.
        "CREATE INDEX i2 ON t(a, b DESC, r)",
        "CREATE INDEX i3 ON t(c)",
        "CREATE INDEX i4 ON t(c COLLATE binary, a)",
        "CREATE INDEX i5 ON t(r) WHERE r > 0",
        "CREATE INDEX i6 ON t(r, a + 1)",
        "CREATE INDEX i7 ON t(v, id, b)",
    };
    for ([_][2][]const u8{
        .{ "i2", "ORDER BY a" },
        .{ "i2", "ORDER BY z, b DESC, r, id" },
        .{ "i2 backward", "ORDER BY a DESC, b, r DESC, rowid DESC" },
        .{ "i2 backward", "ORDER BY a DESC, b" },
        .{ "i2", "ORDER BY a, a DESC, b DESC" },
        .{ "i3", "ORDER BY c, id" },
        .{ "i3 backward", "ORDER BY c DESC, id DESC" },
        .{ "i4", "ORDER BY c COLLATE binary, a" },
        // No two rows are left whose order the other terms could decide.
        .{ "i3", "ORDER BY c, id, b, a" },
        .{ "i7", "ORDER BY v, id, r" },
        // Another direction, a gap, another collation, or an expression.
        .{ "none", "ORDER BY a, b" },
        .{ "none", "ORDER BY a DESC, b DESC" },
        .{ "none", "ORDER BY a, r" },
        .{ "none", "ORDER BY b DESC" },
        .{ "none", "ORDER BY c DESC, id" },
        .{ "none", "ORDER BY c COLLATE rtrim" },
        .{ "none", "ORDER BY p" },
        .{ "none", "ORDER BY a, 1 + 1" },
        .{ "none", "ORDER BY r" },
        // A column with a single value is anywhere in the order.
        .{ "i2", "WHERE a = 1 ORDER BY b DESC" },
        .{ "i2 backward", "WHERE a IS NULL ORDER BY a, b, r DESC" },
        .{ "i2", "WHERE a = 1 AND b = 'x' ORDER BY r, id" },
        .{ "i2", "WHERE a = 1 AND b IN ('x', 'y') ORDER BY b DESC, r" },
        .{ "i2", "WHERE b = 'x' ORDER BY a, r" },
        .{ "i2", "WHERE a = 1 ORDER BY a" },
        .{ "i3", "WHERE c = 'x' ORDER BY c, id" },
        .{ "none", "WHERE c = 'x' ORDER BY c COLLATE binary, a" },
        .{ "none", "WHERE a IN (1, 2) ORDER BY b DESC" },
        .{ "none", "WHERE a > 1 ORDER BY b DESC" },
        .{ "none", "WHERE b = 'x' ORDER BY b" },
        // Only the index that finds the rows counts, or one that is as good.
        .{ "i2 range", "WHERE a > 1 ORDER BY a" },
        .{ "none", "WHERE a = 1 ORDER BY c" },
        .{ "i4", "WHERE c = 'x' COLLATE binary ORDER BY a" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[1]});
        try testing.expectEqualStrings(case[0], try chosenOrder(arena_state.allocator(), table, &indexes, case[1], &.{}, false));
    }
    // For a `min`, as the first value that is not NULL.
    for ([_][2][]const u8{
        .{ "i2 not null", "ORDER BY a" },
        .{ "i2 backward not null", "WHERE a = 1 ORDER BY b" },
        .{ "i2 backward range", "WHERE a = 1 AND b > 'x' ORDER BY b" },
        .{ "i2", "WHERE a IN (1, 2) ORDER BY a" },
        .{ "i2", "WHERE a = 1 ORDER BY a" },
        .{ "none", "WHERE a > 1 ORDER BY b" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[1]});
        try testing.expectEqualStrings(case[0], try chosenOrder(arena_state.allocator(), table, &indexes, case[1], &.{}, true));
    }
    // The first one with all that is needed, or else the first one.
    const both = [_][]const u8{ indexes[0], "CREATE INDEX i2 ON t(a)", "CREATE INDEX i3 ON t(a, c)", "CREATE INDEX i4 ON t(a, c, b)" };
    for ([_]struct { []const u8, []const usize }{ .{ "i2", &.{1} }, .{ "i3", &.{ 1, 3 } }, .{ "i4", &.{ 3, 2 } }, .{ "i2 + table", &.{ 1, 4 } } }) |case| {
        for ([_][]const u8{ "ORDER BY a", "WHERE a > 1 ORDER BY a" }) |rest| {
            const found = try chosenOrder(arena_state.allocator(), table, &both, rest, case[1], false);
            try testing.expectEqualStrings(case[0], try std.mem.replaceOwned(u8, arena_state.allocator(), found, " range", ""));
        }
    }
}

test "index_search: a table without rowids is in the order of its primary key, and its indexes end with that" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const table = "CREATE TABLE t(a INT, b TEXT, c TEXT COLLATE NOCASE, d, PRIMARY KEY(a, b COLLATE nocase DESC)) WITHOUT ROWID";
    const indexes = [_][]const u8{
        "CREATE INDEX i1 ON u(a)", // Page 1 and another table.
        "CREATE INDEX i2 ON u(a)", // The table itself has page 2.
        "CREATE INDEX i3 ON t(d)",
        "CREATE INDEX i4 ON t(a, c)",
    };
    for ([_][2][]const u8{
        .{ "i2", "ORDER BY a" },
        .{ "i2 backward", "ORDER BY a DESC, b COLLATE nocase" },
        .{ "i2", "ORDER BY a, b COLLATE nocase DESC, d, c" },
        .{ "i3 + table", "ORDER BY d" },
        .{ "i3 + table", "ORDER BY d, a, b COLLATE nocase DESC" },
        .{ "i4 + table", "ORDER BY a, c" },
        .{ "i3 + table", "WHERE d = 1 ORDER BY a" },
        .{ "i2", "WHERE a = 1 ORDER BY b COLLATE nocase DESC" },
        .{ "none", "ORDER BY a, b" },
        .{ "none", "ORDER BY d, b COLLATE nocase DESC" },
        .{ "none", "WHERE a = 1 ORDER BY c" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[1]});
        try testing.expectEqualStrings(case[0], try chosenOrder(arena_state.allocator(), table, &indexes, case[1], &.{ 0, 1, 2, 3 }, false));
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
        const found = try search.find(testing.allocator, &memory, &fixture.pager, tree_fixture.test_usable_size, &.{});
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
    const found = try search.find(testing.allocator, &memory, &fixture.pager, tree_fixture.test_usable_size, &.{});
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
        const found = try search.find(testing.allocator, &memory, &fixture.pager, tree_fixture.test_usable_size, &.{});
        defer if (found) |ranges| testing.allocator.free(ranges);
        try testing.expectEqualDeep(case[1], found);
    }
}

/// The same items as in `two_columns`, as rows of a `WITHOUT ROWID` table whose primary key is the first two values. Goes through them in both directions.
fn expectWalked(expected: []const i64, search: Search) !void {
    var fixture: tree_fixture.Fixture = undefined;
    try fixture.init(&two_columns, .{});
    defer fixture.deinit();
    var budget: evaluate.Budget = .{ .gpa = testing.allocator };
    var memory: evaluate.Memory = .init(&budget);
    defer memory.deinit();
    var cursor = fixture.indexCursor(2);
    defer cursor.deinit();
    for ([_]bool{ false, true }) |is_backward| {
        errdefer std.debug.print("backward: {}\n", .{is_backward});
        var items = (try search.start(&memory, &fixture.pager, &.{}, is_backward)).?;
        for (0..expected.len) |i| {
            try testing.expect(try items.next(&cursor));
            try testing.expectEqual(expected[if (is_backward) expected.len - 1 - i else i], try cursor.readRowid(2));
        }
        for (0..2) |_| try testing.expect(!try items.next(&cursor));
        try testing.expectEqual(0, fixture.borrowed());
    }
}

test "index_search: items come one by one in the order of the index, whatever the order of the values is" {
    const a: Expression = .{ .constant = .{ .text = "a" } };
    const b: Expression = .{ .constant = .{ .text = "b" } };
    const terms: []const Term = &.{ .{}, .{ .is_descending = true } };
    const integers = keyOfList(&.{ integer(4), integer(3), integer(1), integer(2), integer(1) });
    try expectWalked(&.{ 3, 9, 1, 2, 3, 8 }, .{ .root_page = 2, .key_len = 2, .terms = terms[0..1], .keys = &.{integers}, .target = .row });
    try expectWalked(&.{ 3, 9, 1, 2, 3, 8 }, .{ .root_page = 2, .key_len = 2, .terms = terms, .keys = &.{ integers, keyOfList(&.{ a, b }) }, .target = .row });
    try expectWalked(&.{ 9, 1, 2, 3, 8 }, .{ .root_page = 2, .key_len = 2, .terms = terms, .keys = &.{integers}, .limits = .{ .lower = &.{}, .upper = &.{limitOf(b, false)} }, .target = .row });
    try expectWalked(&.{ 3, 9, 1, 2, 3 }, .{ .root_page = 2, .key_len = 2, .terms = terms, .keys = &.{}, .limits = .{ .lower = &.{}, .upper = &.{limitOf(integer(2), true)} }, .target = .row });
    try expectWalked(&.{ 1, 2, 3, 8 }, .{ .root_page = 2, .key_len = 2, .terms = terms, .keys = &.{}, .limits = .{ .lower = &.{limitOf(integer(1), false)}, .upper = &.{} }, .target = .row });
    try expectWalked(&.{ 3, 9, 1, 2, 3, 8 }, .{ .root_page = 2, .key_len = 2, .terms = terms, .keys = &.{}, .limits = .not_null, .target = .row });
    try expectWalked(&.{ 3, 9, 1, 2, 3, 8 }, .{ .root_page = 2, .key_len = 2, .terms = &.{}, .keys = &.{}, .target = .row });
    try expectWalked(&.{}, .{ .root_page = 2, .key_len = 2, .terms = terms[0..1], .keys = &.{keyOfList(&.{.{ .constant = .null }})}, .target = .row });
    try expectWalked(&.{}, .{ .root_page = 2, .key_len = 2, .terms = terms, .keys = &.{integers}, .limits = .{ .lower = &.{}, .upper = &.{limitOf(.{ .constant = .null }, false)} }, .target = .row });
}

test "index_search: searches that read the same pages of a broken tree again and again end with an error" {
    // Each item (i, 1) on the root is between two copies of the same three leaves, which have only items with a 0.
    const shared = [_][]const u8{"\x03\x01\x01\x00\x05"};
    var cells: [20]tree_fixture.Node.Item = undefined;
    var items: [20][5]u8 = undefined;
    for (&cells, &items, 1..) |*cell, *item, i| {
        item.* = .{ 3, 1, 1, @intCast(i), 1 };
        cell.* = .{ 3, item };
    }
    var fixture: tree_fixture.Fixture = undefined;
    try fixture.init(&.{
        .{ .index_branch = .{ .cells = &cells, .right = 3 } },
        .{ .index_branch = .{ .cells = &.{ .{ 4, shared[0] }, .{ 5, shared[0] } }, .right = 6 } },
        .{ .index_items = &shared },
        .{ .index_items = &shared },
        .{ .index_items = &shared },
    }, .{});
    defer fixture.deinit();
    var budget: evaluate.Budget = .{ .gpa = testing.allocator };
    var memory: evaluate.Memory = .init(&budget);
    defer memory.deinit();
    var cursor = fixture.indexCursor(2);
    defer cursor.deinit();
    var values: [cells.len]Expression = undefined;
    for (&values, 1..) |*value, i| value.* = .{ .constant = .{ .integer = @intCast(i) } };
    const search: Search = .{ .root_page = 2, .key_len = 2, .terms = &.{ .{}, .{} }, .keys = &.{keyOfList(&values)}, .limits = .{ .lower = &.{}, .upper = &.{limitOf(integer(5), false)} }, .target = .row };
    var found = (try search.start(&memory, &fixture.pager, &.{}, false)).?;
    const result: index_cursor.Error!void = while (found.next(&cursor)) |is_found| {
        if (!is_found) break;
    } else |err| err;
    try testing.expectError(error.Corrupt, result);
    try testing.expect(found.search_count > 1 and found.search_count < cells.len);
}

test "index_search: the primary keys of an index are given once, in the order of the table" {
    // The items have (`b`, 2), (`A`, 1), (`a`, 2), (`b`, 2), and (`B`, 3) after a 1. The table is sorted by the integer from its end, and then by the text.
    const nodes = [_]tree_fixture.Node{
        .{ .index_items = &.{ "\x04\x01\x0f\x01\x01b\x02", "\x04\x01\x0f\x01\x01A\x01", "\x04\x01\x0f\x01\x01a\x02", "\x04\x01\x0f\x01\x01b\x02", "\x04\x01\x0f\x01\x01B\x03" } },
        .{ .index_items = &.{ "\x03\x01\x0f\x03B", "\x03\x01\x0f\x02a", "\x03\x01\x0f\x02c" } },
    };
    var fixture: tree_fixture.Fixture = undefined;
    try fixture.init(&nodes, .{});
    defer fixture.deinit();
    var budget: evaluate.Budget = .{ .gpa = testing.allocator };
    var memory: evaluate.Memory = .init(&budget);
    defer memory.deinit();
    var search: Search = .{ .root_page = 2, .key_len = 1, .terms = &.{.{}}, .keys = &.{keyOfList(&.{integer(1)})}, .target = .{ .primary_key = .{
        .terms = &.{ .{ .is_descending = true }, .{ .collation = .nocase } },
        .places = &.{ null, 1, 0 },
    } } };
    var found = (try search.findKeys(testing.allocator, &memory, &fixture.pager, tree_fixture.test_usable_size, &.{})).?;
    defer found.deinit();
    try testing.expectEqual(0, fixture.borrowed());
    const expected = [_][]const Value{ &.{ .{ .integer = 3 }, .{ .text = "B" } }, &.{ .{ .integer = 2 }, .{ .text = "a" } }, &.{ .{ .integer = 2 }, .{ .text = "b" } }, &.{ .{ .integer = 1 }, .{ .text = "A" } } };
    try testing.expectEqual(expected.len, found.keys.items.len);
    for (expected, found.keys.items) |values, key| try testing.expectEqualDeep(values, key.values);

    // The table has the first two rows, but not the third.
    {
        var cursor = fixture.indexCursor(3);
        defer cursor.deinit();
        for (0..2) |_| try testing.expect(try found.next(&cursor));
        try testing.expectError(error.Corrupt, found.next(&cursor));
    }

    // An item with another number of values.
    search.target.primary_key.places = &.{ null, 1, 0, null };
    try testing.expectError(error.Corrupt, search.findKeys(testing.allocator, &memory, &fixture.pager, tree_fixture.test_usable_size, &.{}));
    try testing.expectEqual(0, fixture.borrowed());
}
