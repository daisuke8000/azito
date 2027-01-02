//! Keeps the rows of a table of a join in memory, so that those with a certain value are found without reading the table again.
//!
//! A table that is joined with an `=` or `IS`, as in `a JOIN b ON a.k = b.k`, would have to be read as a whole for each row of the tables before it if neither the rowid nor an index finds
//! its rows. Instead, its rows are kept here while it is read for the first time. `scan.zig` tells when that is done, and looks for the rows here from the second time on.
//!
//! The values that are compared are kept after the conversion of the comparison, and are found by its collation. So 1 and 1.0 are the same, and 9007199254740993 and 9007199254740992.0
//! are not. NULL is equal to nothing for an `=`, and to NULL for an `IS`. If there are several comparisons, the rows are found with all of them together.
//!
//! Of each row, everything that the statement can need is kept too, if it is in the page of the row. Nothing else is read for that. If a value is in an overflow page, or cannot be read, only
//! the place of the row is kept. Then the row is read again when it is found, as far as it is needed. So damage in a row that is not found is not noticed, as with an index.
//!
//! All of this counts as what the statement holds. If that is too much, everything is forgotten, and the table has to be read each time.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Collation = @import("compare.zig").Collation;
const Column = @import("create_table.zig").Column;
const convert = @import("convert.zig");
const Cursor = @import("database.zig").Cursor;
const Definition = @import("create_table.zig").Definition;
const distinct = @import("distinct.zig");
const evaluate = @import("evaluate.zig");
const Expression = @import("evaluate.zig").Expression;
const index_search = @import("index_search.zig");
const isNull = @import("compare.zig").isNull;
const ItemPlace = @import("index_cursor.zig").ItemPlace;
const missingValue = @import("default_value.zig").missingValue;
const overflow = @import("overflow.zig");
const record = @import("record.zig");
const Value = @import("record.zig").Value;
const testing = std.testing;

/// How the rows of one table are found. It does not change while the statement runs.
pub const Plan = struct {
    /// The comparisons, at least one.
    equalities: []const index_search.Equality,
    /// The collation of each of `equalities`.
    collations: []const Collation,
    /// For each of `Definition.record_columns`, which of the values of `HeldRows.Row` it is. null if the statement does not need it.
    places: []const ?usize,
    /// How many values a row has.
    value_count: usize,
    /// Where the values are in a row of the table.
    in_row: []const Stored,
    /// The same for an item of the index that is read in the place of the table. Empty if there is none.
    in_item: []const Stored,

    /// Where a value is in the content of a row or an item.
    pub const Stored = struct {
        position: usize,
        /// Which of the values of `HeldRows.Row` it is.
        place: usize,
        column: *const Column,

        fn isBefore(_: void, a: Stored, b: Stored) bool {
            return a.position < b.position;
        }
    };

    /// `needed` has the index in `Definition.columns` of every column that the statement needs, in any order and any number of times. `cover` is the one of the index that is read in the place
    /// of the table.
    pub fn init(arena: Allocator, equalities: []const index_search.Equality, definition: *const Definition, needed: []const usize, cover: ?*const index_search.Search.Cover) Allocator.Error!Plan {
        const collations = try arena.alloc(Collation, equalities.len);
        for (collations, equalities) |*collation, *equality| collation.* = equality.rule.collation;
        const places = try arena.alloc(?usize, definition.record_columns.len);
        @memset(places, null);
        var in_row: std.ArrayList(Stored) = .empty;
        var in_item: std.ArrayList(Stored) = .empty;
        for (needed) |wanted| {
            // As in `scan.TableNeeds`, this is the first one if the primary key has a column twice.
            const position = std.mem.findScalar(usize, definition.record_columns, wanted).?;
            if (places[position] != null) continue;
            const place = in_row.items.len;
            places[position] = place;
            const column = &definition.columns[wanted];
            try in_row.append(arena, .{ .position = position, .place = place, .column = column });
            if (cover) |found| try in_item.append(arena, .{ .position = found.positions[position].?, .place = place, .column = column });
        }
        for ([_][]Stored{ in_row.items, in_item.items }) |list| std.mem.sortUnstable(Stored, list, {}, Stored.isBefore);
        return .{ .equalities = equalities, .collations = collations, .places = places, .value_count = in_row.items.len, .in_row = in_row.items, .in_item = in_item.items };
    }

    /// What the conditions say about the rows for one row of the tables before.
    pub const Wanted = union(enum) {
        /// Nothing, because a value is refused. It is refused only if a row needs it, so the conditions have to be computed for each row.
        anything,
        /// No row can meet them.
        nothing,
        /// A row can meet them only if it has the same key.
        key: []const Value,
    };

    /// Computes the values to look for. `row` has the values of the tables before. Nothing stays in `memory`. `kept` owns the result, and its budget does not count that.
    pub fn compute(self: *const Plan, memory: *evaluate.Memory, kept: *evaluate.Memory, row: []const Value) Allocator.Error!Wanted {
        const key = try kept.uncounted().alloc(Value, self.equalities.len);
        var has_match = true;
        // All of them are computed, because one that is refused counts even if another one leaves no rows.
        for (key, self.equalities) |*to, *equality| {
            var inner = memory.inner();
            defer inner.deinit();
            const value = index_search.computeValue(&inner, equality.value, row, equality.rule.conversion) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                else => return .anything,
            };
            if (isNull(value) and !equality.matches_null) has_match = false;
            to.* = (try distinct.copyRow(kept.uncounted(), &.{value}))[0];
        }
        return if (has_match) .{ .key = key } else .nothing;
    }

    /// The key of a row of the table. `row` has its values by the places of `index_search.Equality`. The result points into `row` and `arena`. Returns null if the row
    /// cannot be found by a key.
    pub fn keyOf(self: *const Plan, arena: Allocator, row: []const Value) Allocator.Error!?[]const Value {
        const key = try arena.alloc(Value, self.equalities.len);
        for (key, self.equalities) |*to, *equality| {
            const value = row[equality.place];
            to.* = switch (equality.rule.conversion) {
                .none => value,
                .numeric => try convert.applyAffinity(arena, value, .numeric),
                // The column has the type `TEXT`, so it has a number only in a broken file. That becomes text only if it is compared with a text.
                .text => if (value == .integer or value == .real) return null else value,
            };
        }
        return key;
    }

    /// Whether a row can be equal to anything.
    fn canMatch(self: *const Plan, key: []const Value) bool {
        for (key, self.equalities) |value, *equality| if (isNull(value) and !equality.matches_null) return false;
        return true;
    }

    /// Whether a row with the key `a` is equal to `b`, which is one that `compute` returned.
    pub fn isSame(self: *const Plan, a: []const Value, b: []const Value) bool {
        return self.canMatch(a) and (distinct.Context{ .collations = self.collations }).eql(a, b);
    }
};

/// The rows of one table that were kept.
pub const HeldRows = struct {
    budget: *evaluate.Budget,
    plan: *const Plan,
    /// Owns the keys and values.
    arena: std.heap.ArenaAllocator,
    /// In the order in which they were read.
    rows: std.ArrayList(Row) = .empty,
    /// The rows with each key.
    known: Known = .empty,
    state: State = .empty,

    const Known = std.HashMapUnmanaged([]const Value, Chain, distinct.Context, std.hash_map.default_max_load_percentage);

    /// The first and the last row with the same key. `Row.next` leads from one to the next.
    const Chain = struct { first: usize, last: usize };

    /// How much of the table is there.
    pub const State = enum {
        /// The table was not read yet.
        empty,
        /// It is being read, and its rows are added. If that ends before its last row, `start` has to be called again.
        filling,
        /// Every row that can be equal to anything is there.
        complete,
        /// There are too many rows, or one that cannot be found by a key.
        given_up,
    };

    /// A row as it was read.
    pub const Row = struct {
        /// `Scan.Level.row_number`
        number: usize,
        place: Place,
        /// Everything that the statement needs, by `Plan.places`. null if the row has to be read again for that.
        values: ?[]const Value,
        /// The next row with the same key.
        next: ?usize = null,
    };

    /// Where a row is found again.
    pub const Place = struct {
        /// 0 if the table has no rowids. For a `SELECT` in the `FROM`, the number of the row, counting from 0.
        rowid: i64,
        /// The place of the row in a `WITHOUT ROWID` table, or of the item that stands for the row. null if the rowid finds it.
        item: ?ItemPlace,
    };

    /// Goes through the rows with one key in the order in which they were read.
    pub const Walk = struct {
        following: ?usize,
        /// The current row. It is there after `next` returned it.
        row: *const Row = undefined,

        /// For no rows.
        pub const none: Walk = .{ .following = null };

        /// Returns null when there are no more rows.
        pub fn next(self: *Walk, held: *const HeldRows) ?*const Row {
            self.row = &held.rows.items[self.following orelse return null];
            self.following = self.row.next;
            return self.row;
        }
    };

    /// Allocates nothing. `budget` and `plan` have to stay where they are until `clear`.
    pub fn init(budget: *evaluate.Budget, plan: *const Plan) HeldRows {
        return .{ .budget = budget, .plan = plan, .arena = .init(budget.allocator()) };
    }

    /// Frees all memory and forgets all rows.
    pub fn clear(self: *HeldRows) void {
        self.known.deinit(self.budget.allocator());
        self.rows.deinit(self.budget.allocator());
        self.arena.deinit();
        self.* = .init(self.budget, self.plan);
    }

    /// Call this before the first row is read. Each row has to be given to `add` then.
    pub fn start(self: *HeldRows) void {
        self.clear();
        self.state = .filling;
    }

    /// Call this after the last row was read.
    pub fn finish(self: *HeldRows) void {
        if (self.state == .filling) self.state = .complete;
    }

    /// Frees all memory. From now on, no row is kept.
    pub fn giveUp(self: *HeldRows) void {
        self.clear();
        self.state = .given_up;
    }

    /// Keeps a row with this key, which `Plan.keyOf` returned. `content` is its whole content, and `stored` tells where the values are in there. If there is no room in the budget, gives up. Nothing
    /// points into `key` or `content` afterwards.
    pub fn add(self: *HeldRows, scratch: Allocator, key: []const Value, number: usize, place: Place, content: overflow.PayloadReader, stored: []const Plan.Stored) Allocator.Error!void {
        std.debug.assert(self.state == .filling);
        if (!self.plan.canMatch(key)) return;
        const values = try valuesInPage(scratch, content, stored, self.plan.value_count);
        try self.addOrGiveUp(key, .{ .number = number, .place = place, .values = values });
    }

    /// Like `add` for a row that is found again by its place.
    pub fn addPlace(self: *HeldRows, key: []const Value, number: usize, place: Place) Allocator.Error!void {
        std.debug.assert(self.state == .filling);
        if (!self.plan.canMatch(key)) return;
        try self.addOrGiveUp(key, .{ .number = number, .place = place, .values = null });
    }

    fn addOrGiveUp(self: *HeldRows, key: []const Value, row: Row) Allocator.Error!void {
        // What failed before this was not for a lack of room.
        self.budget.is_full = false;
        self.addRow(key, row) catch |err| switch (self.budget.explain(err)) {
            error.TooBig => self.giveUp(),
            error.OutOfMemory => |e| return e,
        };
    }

    fn addRow(self: *HeldRows, key: []const Value, row: Row) Allocator.Error!void {
        const gpa = self.budget.allocator();
        const arena = self.arena.allocator();
        const index = self.rows.items.len;
        const added = try self.rows.addOne(gpa);
        added.* = row;
        if (row.values) |values| added.values = try distinct.copyRow(arena, values);
        const entry = try self.known.getOrPutContext(gpa, key, .{ .collations = self.plan.collations });
        if (entry.found_existing) {
            self.rows.items[entry.value_ptr.last].next = index;
            entry.value_ptr.last = index;
        } else {
            entry.value_ptr.* = .{ .first = index, .last = index };
            entry.key_ptr.* = try distinct.copyRow(arena, key);
        }
    }

    /// The rows with this key, which `Plan.compute` returned. Can be called only if the state is `complete`.
    pub fn find(self: *const HeldRows, key: []const Value) Walk {
        std.debug.assert(self.state == .complete);
        const chain = self.known.getContext(key, .{ .collations = self.plan.collations }) orelse return .none;
        return .{ .following = chain.first };
    }

    /// Reads the values that `stored` tells of without reading another page. Returns null if one of them is not in the page, or cannot be read. They point into the page and `arena`.
    fn valuesInPage(arena: Allocator, content: overflow.PayloadReader, stored: []const Plan.Stored, value_count: usize) Allocator.Error!?[]const Value {
        const values = try arena.alloc(Value, value_count);
        if (stored.len == 0) return values;
        readInPage(arena, content, stored, values) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            // The row is read again if it is needed. Then this is refused, if it is not only in another page.
            error.NotInPage, error.Corrupt, error.Unsupported => return null,
        };
        return values;
    }

    fn readInPage(arena: Allocator, content: overflow.PayloadReader, stored: []const Plan.Stored, values: []Value) (Allocator.Error || error{ NotInPage, Corrupt, Unsupported })!void {
        const local = content.payload.local;
        const header_len = try record.Fields.headerLen(local, content.payload.len);
        if (header_len > local.len) return error.NotInPage;
        var fields: record.Fields = try .init(local[0..header_len], content.payload.len);
        var position: usize = 0;
        for (stored) |wanted| {
            // A row that is older than the column has no value for it.
            const found: ?record.Field = while (try fields.next()) |field| {
                defer position += 1;
                if (position == wanted.position) break field;
            } else null;
            const value = if (found) |field| value: {
                if (field.offset + field.len > local.len) return error.NotInPage;
                break :value try field.decode(local[field.offset..][0..field.len]);
            } else try missingValue(arena, wanted.column.*);
            values[wanted.place] = Cursor.convertStored(value, wanted.column.*);
        }
    }
};

/// A `HeldRows` for a table with one column, and what it is filled with.
const Filled = struct {
    budget: evaluate.Budget,
    arena_state: std.heap.ArenaAllocator,
    plan: Plan,
    held: HeldRows,

    /// The value that is looked for is the first one of a row of the tables before, and the one of this table is the first one of its own row.
    fn init(self: *Filled, gpa: Allocator, max: usize, rule: evaluate.Rule, matches_null: bool) !void {
        self.budget = .{ .gpa = gpa, .max = max };
        self.arena_state = .init(gpa);
        errdefer self.arena_state.deinit();
        const arena = self.arena_state.allocator();
        const operand = try arena.create(@import("resolve.zig").Expression);
        operand.* = .null;
        const value = try arena.create(evaluate.Expression);
        value.* = .{ .column = 0 };
        const equalities = try arena.dupe(index_search.Equality, &.{.{ .operand = operand, .place = 0, .value = value, .rule = rule, .matches_null = matches_null, .needs_row = true }});
        self.plan = .{
            .equalities = equalities,
            .collations = try arena.dupe(Collation, &.{rule.collation}),
            .places = &.{},
            .value_count = 0,
            .in_row = &.{},
            .in_item = &.{},
        };
        self.held = .init(&self.budget, &self.plan);
        self.held.start();
    }

    fn deinit(self: *Filled) void {
        self.held.clear();
        std.debug.assert(self.budget.total == 0);
        self.arena_state.deinit();
    }

    /// Adds a row for each of `values`, as far as there is room.
    fn fill(self: *Filled, values: []const Value) !void {
        const arena = self.arena_state.allocator();
        for (values, 0..) |value, number| {
            const key = try self.plan.keyOf(arena, &.{value}) orelse return self.held.giveUp();
            if (self.held.state != .filling) return;
            // Nothing is read from the content, because no value is needed.
            try self.held.add(arena, key, number, .{ .rowid = 0, .item = null }, undefined, &.{});
        }
        self.held.finish();
    }

    /// Checks which rows are found for `value`, by their numbers.
    fn expect(self: *Filled, expected: []const usize, value: Value) !void {
        var memory: evaluate.Memory = .init(&self.budget);
        defer memory.deinit();
        var kept: evaluate.Memory = .init(&self.budget);
        defer kept.deinit();
        var walk: HeldRows.Walk = switch (try self.plan.compute(&memory, &kept, &.{value})) {
            .anything => return error.Refused,
            .nothing => .none,
            .key => |key| self.held.find(key),
        };
        for (expected) |number| try testing.expectEqual(number, (walk.next(&self.held) orelse return error.NotFound).number);
        try testing.expectEqual(null, walk.next(&self.held));
    }
};

test "held_rows: rows are found by the value that the comparison sees, in the order in which they were read" {
    const values = [_]Value{ .{ .integer = 1 }, .{ .text = "1" }, .{ .real = 1 }, .null, .{ .text = "a " }, .{ .integer = 9007199254740993 }, .{ .real = 9007199254740992 }, .{ .text = "A" }, .{ .blob = "a" }, .{ .integer = 1 }, .null };
    for ([_]struct { evaluate.Rule, bool, []const struct { Value, []const usize } }{
        .{ .{}, false, &.{
            .{ .{ .integer = 1 }, &.{ 0, 2, 9 } },
            .{ .{ .real = 1 }, &.{ 0, 2, 9 } },
            .{ .{ .text = "1" }, &.{1} },
            .{ .null, &.{} },
            .{ .{ .integer = 9007199254740992 }, &.{6} },
            .{ .{ .integer = 9007199254740993 }, &.{5} },
            .{ .{ .text = "a" }, &.{} },
            .{ .{ .blob = "a" }, &.{8} },
        } },
        .{ .{ .conversion = .numeric, .collation = .nocase }, true, &.{
            .{ .{ .text = "1.0" }, &.{ 0, 1, 2, 9 } },
            .{ .null, &.{ 3, 10 } },
            .{ .{ .real = std.math.nan(f64) }, &.{ 3, 10 } },
            .{ .{ .text = "a" }, &.{7} },
            .{ .{ .text = "9007199254740993" }, &.{5} },
        } },
        .{ .{ .collation = .rtrim }, false, &.{ .{ .{ .text = "a" }, &.{4} }, .{ .{ .text = "A  " }, &.{7} } } },
    }) |case| {
        var filled: Filled = undefined;
        try filled.init(testing.allocator, 1 << 20, case[0], case[1]);
        defer filled.deinit();
        try filled.fill(&values);
        try testing.expectEqual(.complete, filled.held.state);
        for (case[2]) |one| {
            errdefer std.debug.print("looked for {any} with {any}\n", .{ one[0], case[0] });
            try filled.expect(one[1], one[0]);
        }
    }
}

test "held_rows: a number in a column for text cannot be found by a key" {
    var filled: Filled = undefined;
    try filled.init(testing.allocator, 1 << 20, .{ .conversion = .text }, false);
    defer filled.deinit();
    try filled.fill(&.{ .{ .text = "1" }, .{ .blob = "1" } });
    try filled.expect(&.{0}, .{ .integer = 1 });
    filled.held.start();
    try filled.fill(&.{ .{ .text = "1" }, .{ .integer = 1 } });
    try testing.expectEqual(.given_up, filled.held.state);
}

test "held_rows: above the limit everything is freed, and a lack of memory is reported without a leak" {
    var values: [200]Value = undefined;
    for (&values, 0..) |*value, i| value.* = .{ .integer = @intCast(i % 150) };
    for ([_]usize{ 0, 100, 1000, 10_000, 1 << 20 }) |max| {
        var filled: Filled = undefined;
        try filled.init(testing.allocator, max, .{}, false);
        defer filled.deinit();
        try filled.fill(&values);
        try testing.expectEqual(if (max < 1 << 20) HeldRows.State.given_up else .complete, filled.held.state);
        if (max < 1 << 20) try testing.expectEqual(0, filled.budget.total) else try filled.expect(&.{ 7, 157 }, .{ .integer = 7 });
        try testing.expect(!filled.budget.is_full);
    }
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator, rows: []const Value) !void {
            var filled: Filled = undefined;
            try filled.init(gpa, 1 << 20, .{}, false);
            defer filled.deinit();
            try filled.fill(rows);
            try filled.expect(&.{3}, .{ .real = 3 });
        }
    }.run, .{values[0..100]});
}
