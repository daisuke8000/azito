//! Finds which rows of a table can meet the conditions of a `WHERE` with one of its indexes, so that only these are read.
//!
//! A condition can be used if it compares a column with something that needs no value of the row: with `=`, `IS`, or `IN`, or with `IS NULL`. As in
//! sqlite3, a `+` before the column makes it another expression. The items of an index are sorted by the values that its columns have in the
//! table, and with its own collations. So the comparison has to use the same collation, and may not convert the value of the column first, as
//! `s = CAST(5 AS INT)` does for a column with the type `TEXT`.
//!
//! The conditions have to settle the first columns of the index, without a gap. Of several indexes, the one with the most such columns is used.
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
        const arena = memory.uncounted();
        var computed: std.ArrayList(Value) = try .initCapacity(arena, self.values.len);
        for (self.values) |*expression| {
            const value = try evaluate.evaluate(memory, expression, &.{});
            if (isNull(value) and !self.matches_null) continue;
            computed.appendAssumeCapacity(switch (self.conversion) {
                .none => value,
                .numeric => try convert.applyAffinity(arena, value, .numeric),
                .text => try convert.applyAffinity(arena, value, .text),
            });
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

/// An index, and what the conditions say about its first columns. `Finder` makes it.
pub const Search = struct {
    root_page: u32,
    /// How many values come before the rowid in each item.
    key_len: usize,
    /// How the items are sorted by each of `keys`.
    terms: []const Term,
    /// There is at least one.
    keys: []const Key,

    /// Every file can take this many steps. One with many rows on a page needs more of them than it has pages.
    const min_steps = 4096;
    /// So that the memory for the rowids has a limit, however large the file is. Each takes 16 bytes.
    const max_steps = 1 << 20;

    /// Returns the rowids in the items that have the values of `keys`, in the form of `rowid_range.Set.ranges`. Each of them has to be one of a row.
    /// Returns null if the index should not be used. `gpa` owns the result, and the rowids do not count for the budget of `memory`. Some values stay in `memory`.
    pub fn find(self: *const Search, gpa: Allocator, memory: *evaluate.Memory, pager: *Pager, usable_size: u32) index_cursor.Error!?[]const Range {
        const arena = memory.uncounted();
        // All of them are computed first, because one that is refused counts even if another one leaves no rows.
        var lists = try arena.alloc([]const Value, self.keys.len);
        for (lists, self.keys, self.terms) |*list, key, term| list.* = key.compute(memory, term.collation) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return null,
        };
        for (lists) |list| if (list.len == 0) return &.{};

        // There is one search for each way to take a value from every list. The other conditions are computed for the rows anyway, so if that is too
        // much, the last columns can be left out.
        const limit = std.math.clamp(pager.page_count, min_steps, max_steps);
        while (lists.len > 1 and countSearches(lists) > limit) lists.len -= 1;
        const places = try arena.alloc(usize, lists.len);
        @memset(places, 0);
        const values = try arena.alloc(Value, lists.len);

        var cursor: IndexCursor = .init(pager, usable_size, self.root_page);
        defer cursor.deinit();
        var found: std.ArrayList(Range) = .empty;
        defer found.deinit(gpa);
        // A search, an item, and an overflow page of one are a step each.
        var steps: usize = 0;
        while (true) {
            for (values, lists, places) |*value, list, place| value.* = list[place];
            steps += 1;
            if (steps > limit) return null;
            var is_at_item = try cursor.seek(self.terms, values, .first);
            while (is_at_item and try cursor.startsWith(self.terms, values)) : (is_at_item = try cursor.next()) {
                steps += 1 + try cursor.overflowPageCount();
                if (steps > limit) return null;
                const rowid = try cursor.readRowid(self.key_len);
                try found.append(gpa, .{ .first = rowid, .last = rowid });
            }
            if (!advance(places, lists)) return try rowid_range.merge(gpa, &found);
        }
    }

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
    indexes: []const Index,
    /// What is known of each column of the table. Empty if there are no indexes.
    columns: []Known,

    const Known = struct {
        /// For `IS NULL`, which compares with no collation.
        null_key: ?Key = null,
        by_collation: std.EnumArray(Collation, ?Key) = .initFill(null),
    };

    /// `indexes` are those that can be used of the table with this `definition`, which has rowids. Each of them can still have `Index.is_usable` as false.
    pub fn init(arena: Allocator, definition: *const Definition, indexes: []const Index) Allocator.Error!Finder {
        const columns = try arena.alloc(Known, if (indexes.len > 0) definition.columns.len else 0);
        @memset(columns, .{});
        return .{ .arena = arena, .definition = definition, .indexes = indexes, .columns = columns };
    }

    /// Takes one of the conditions between the outer `AND`s. `prepared` was made from it. `uses` are the places that it needs, each
    /// as often as it is written.
    pub fn add(self: *Finder, condition: *const Resolved, prepared: *const Expression, uses: []const usize) Allocator.Error!void {
        // If the column is the only value of the row, the other side is a constant.
        if (self.columns.len == 0 or uses.len != 1) return;
        const inner = resolve.withoutCollate(condition);
        switch (inner.*) {
            .unary => |*unary| if (unary.operator == .is_null) self.addNull(unary.operand),
            .binary => |*binary| {
                if (binary.operator != .equal and binary.operator != .is) return;
                switch (prepared.*) {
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
                }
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
        return countLists(a) < countLists(b);
    }

    fn countLists(search: *const Search) usize {
        var count: usize = 0;
        for (search.keys) |key| count += @intFromBool(key.values.len > 1);
        return count;
    }

    fn searchOf(self: *const Finder, index: *const Index) Allocator.Error!?Search {
        var terms: std.ArrayList(Term) = .empty;
        var keys: std.ArrayList(Key) = .empty;
        for (index.key, 0..) |*column, i| {
            // A column that is there twice would be looked for with each pair of values from its list.
            if (isRepeated(index.key[0..i], column)) break;
            const collation = Collation.parse(column.collation) catch break;
            const key = self.keyOf(column, collation) orelse break;
            try terms.append(self.arena, .{ .collation = collation, .is_descending = column.is_descending });
            try keys.append(self.arena, key);
        }
        if (keys.items.len == 0) return null;
        return .{ .root_page = index.root_page, .key_len = index.key.len, .terms = terms.items, .keys = keys.items };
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
};

/// Writes the index that is chosen for `condition`, with the number of values that it has for each column.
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
    var finder: Finder = try .init(arena, &parsed.definition, collector.indexes.items);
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
        .{ "none", "a > 1 AND b > 'x'" },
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
