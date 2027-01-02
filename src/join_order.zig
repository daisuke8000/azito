//! Chooses the order in which the tables of a statement are read, so that as few of them as possible are read from their first row to their last.
//!
//! Every table but the first one is read again for each row of the tables before it, unless its rows can be kept in memory, which needs room for them. So it matters most whether the conditions then find its rows by the rowid, by an index, or by the
//! primary key of a `WITHOUT ROWID` table. They do so if they compare it with constants, or with values of tables that are read before. So with `a.k = b.k` and an index
//! on `a.k`, `b` has to come first.
//!
//! Only statements whose tables are all joined with `,`, `JOIN`, or `INNER JOIN` have another order than the written one. sqlite3 keeps the order of a `CROSS JOIN` too. If a condition has a function, a `LIKE`, or a
//! `GLOB`, the written order stays as well: these can be refused for a row, and the order decides for which rows they are computed.
//!
//! Of several orders with the same number of such tables, the written one is used if it is one of them. Otherwise, each table comes as early as it is written, as far as that
//! number allows.
//!
//! There are too many orders to try all. But it is enough to know which tables are read from first to last, because those that can be found from them can follow in any order that finds them. If each condition compares
//! only two tables, these are known without trying. Otherwise, sets of tables are tried until there is none left or too much was done. Then the best one so far is used.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Conditions = @import("conditions.zig").Conditions;
const Definition = @import("create_table.zig").Definition;
const evaluate = @import("evaluate.zig");
const Finder = @import("index_search.zig").Finder;
const Index = @import("table_index.zig").Index;
const max_tables = resolve.max_tables;
const resolve = @import("resolve.zig");
const Resolved = resolve.Expression;
const rowid_range = @import("rowid_range.zig");
const Value = @import("record.zig").Value;
const testing = std.testing;

/// Some of the tables, by their indexes.
const Set = std.bit_set.IntegerBitSet(max_tables);

/// Returns the order, as `resolve.resolveInOrder` takes it, or null if that is the written one. `query` has the tables in the written order, and `definitions` are theirs. `conditions` are all that decide
/// about its rows, and they have been prepared before with the same `definitions` and `variables`, so none is refused. `indexes` has those of each table that can be used, as for `Finder.init`. The caller frees the result with `gpa`.
pub fn choose(gpa: Allocator, query: *const resolve.Query, conditions: *const Conditions, definitions: []const *const Definition, variables: []const Value, indexes: []const []const Index) evaluate.PrepareError!?[]const usize {
    if (query.tables.len < 2) return null;
    for (query.tables) |*table| if (table.join != .inner) return null;
    for (conditions.list.items) |condition| if (dependsOnRows(condition.expression)) return null;

    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const tables = try scratch.alloc(Access, query.tables.len);
    @memset(tables, .{});
    const finders = try scratch.alloc(Finder, tables.len);
    for (finders, indexes, 0..) |*finder, of_table, table| finder.* = try .init(scratch, definitions, table, variables, of_table);
    var uses: std.ArrayList(usize) = .empty;
    var preparer: evaluate.Preparer = .{ .arena = scratch, .definitions = definitions, .variables = variables, .uses = &uses };
    for (conditions.list.items) |condition| {
        uses.clearRetainingCapacity();
        const prepared = try preparer.prepareCondition(condition.expression);
        // This is computed before any table is read.
        if (prepared.is_constant) continue;
        const sources = preparer.columns.items;
        var used: Set = .empty;
        for (uses.items) |place| used.set(sources[place].table().?);
        // A condition belongs to the last table that it needs, so it can find the rows of any of them if the others come before.
        var rest = used.iterator(.{});
        while (rest.next()) |table| {
            var others = used;
            others.unset(table);
            if (tables[table].isFoundAfter(others)) continue;
            var searches: std.ArrayList(rowid_range.Search) = .empty;
            try rowid_range.addSearches(scratch, definitions, variables, table, &searches, condition.expression, &prepared.expression, false, 0);
            if (searches.items.len > 0 or
                rowid_range.Lookup.of(table, condition.expression, &prepared.expression, sources, uses.items, 0) != null or
                try finders[table].finds(condition.expression, &prepared.expression, sources, uses.items)) try tables[table].add(scratch, others);
        }
    }
    return orderOf(gpa, tables);
}

/// Whether the expression can be refused for the values of some rows. What else can be refused needs more memory than there may be, and then the statement runs again in the written order.
///
/// A tree can be deep and this calls itself, so it must not need much of the stack.
fn dependsOnRows(expression: *const Resolved) bool {
    const inner = resolve.withoutAlias(expression);
    switch (inner.*) {
        .call, .match => return true,
        .name => |*reference| return reference.* == .derived and dependsOnRows(reference.derived.expression),
        .null, .number, .text, .blob, .variable => return false,
        .unary => |*unary| return dependsOnRows(unary.operand),
        .binary => |*binary| return dependsOnRows(binary.left) or dependsOnRows(binary.right),
        .between => |*between| return dependsOnRows(between.value) or dependsOnRows(between.lower) or dependsOnRows(between.upper),
        .in => |*in| {
            for (in.items) |*item| if (dependsOnRows(item)) return true;
            return dependsOnRows(in.value);
        },
        .case => |*case| {
            for (case.branches) |*branch| if (dependsOnRows(&branch.when) or dependsOnRows(&branch.then)) return true;
            if (case.operand) |operand| if (dependsOnRows(operand)) return true;
            return if (case.otherwise) |otherwise| dependsOnRows(otherwise) else false;
        },
        .collate => |*collate| return dependsOnRows(collate.operand),
        .cast => |*cast| return dependsOnRows(cast.operand),
    }
}

/// When the conditions find the rows of a table.
const Access = struct {
    /// Whether they always do, because they compare them with constants.
    is_always_found: bool = false,
    /// They do so after any one of these tables.
    after_one: Set = .empty,
    /// They do so after all tables of one of these, too. Each has more than one.
    after_all: std.ArrayList(Set) = .empty,

    /// A statement can have so many different ones only on purpose. Those after these are ignored, and then only a good order can be missed.
    const max_sets = 64;

    fn isFoundAfter(self: *const Access, before: Set) bool {
        if (self.is_always_found or self.after_one.intersectWith(before).count() > 0) return true;
        for (self.after_all.items) |needed| if (needed.subsetOf(before)) return true;
        return false;
    }

    fn add(self: *Access, arena: Allocator, needed: Set) Allocator.Error!void {
        switch (needed.count()) {
            0 => self.is_always_found = true,
            1 => self.after_one.setUnion(needed),
            else => if (self.after_all.items.len < max_sets) try self.after_all.append(arena, needed),
        }
    }
};

/// `tables` are in the written order. Returns null if that is as good as any other, or else the indexes of all tables in the chosen order, which the caller frees with `gpa`.
fn orderOf(gpa: Allocator, tables: []const Access) Allocator.Error!?[]const usize {
    var before: Set = .empty;
    var written_count: usize = 0;
    for (tables, 0..) |*table, i| {
        if (!table.isFoundAfter(before)) written_count += 1;
        before.set(i);
    }
    var fewest: Fewest = .{ .tables = tables, .all = before, .count = written_count };
    fewest.search(.empty, fewest.all);
    const read_whole = fewest.found orelse return null;

    const order = try gpa.alloc(usize, tables.len);
    var placed: Set = .empty;
    for (order) |*next| {
        next.* = for (tables, 0..) |*table, i| {
            if (!placed.isSet(i) and (read_whole.isSet(i) or table.isFoundAfter(placed))) break i;
        } else unreachable; // All tables can be found from these.
        placed.set(next.*);
    }
    return order;
}

/// Looks for the smallest set of tables from which all others can be found, one after the other.
const Fewest = struct {
    tables: []const Access,
    all: Set,
    /// How many are in `found`, or as long as that is null, the number that there have to be fewer than.
    count: usize,
    found: ?Set = null,
    /// How often it was looked up whether a table is found.
    step_count: usize = 0,

    /// This takes some milliseconds.
    const max_steps = 1 << 21;

    /// Tries the sets that have all of `start`, and besides them only some of `allowed`.
    fn search(self: *Fewest, start: Set, allowed: Set) void {
        var chosen = start;
        var reached = self.reach(chosen);
        var candidates = allowed;
        while (true) {
            if (reached.eql(self.all)) {
                if (chosen.count() < self.count) {
                    self.count = chosen.count();
                    self.found = chosen;
                }
                return;
            }
            if (chosen.count() + 1 >= self.count or self.step_count > max_steps) return;
            candidates = candidates.differenceWith(reached);
            if (!self.reach(reached.unionWith(candidates)).eql(self.all)) return;

            // A table that can be found from another one is never better than that one.
            var from_each: [max_tables]Set = undefined;
            var each = candidates.iterator(.{});
            while (each.next()) |table| from_each[table] = self.reachWith(reached, table);
            const compared = candidates;
            each = compared.iterator(.{});
            while (each.next()) |table| {
                var others = compared.iterator(.{});
                while (others.next()) |other| {
                    if (other == table or !from_each[other].isSet(table)) continue;
                    if (!from_each[table].isSet(other) or other < table) candidates.unset(table);
                }
            }

            // One that cannot be found from all others together has to be in every set. If each condition compares only two tables, that is so for all that are left.
            var needed: Set = .empty;
            each = candidates.iterator(.{});
            while (each.next()) |table| {
                var others = candidates;
                others.unset(table);
                if (!self.reach(reached.unionWith(others)).isSet(table)) needed.set(table);
            }
            if (needed.count() > 0) {
                chosen.setUnion(needed);
                reached = self.reach(reached.unionWith(needed));
                continue;
            }

            // First the sets with the one from which most others are found, and then those without it.
            var best: usize = candidates.findFirstSet().?;
            each = candidates.iterator(.{});
            while (each.next()) |table| if (from_each[table].count() > from_each[best].count()) {
                best = table;
            };
            candidates.unset(best);
            var with_best = chosen;
            with_best.set(best);
            self.search(with_best, candidates);
        }
    }

    fn reachWith(self: *Fewest, start: Set, table: usize) Set {
        var with = start;
        with.set(table);
        return self.reach(with);
    }

    /// `start` and all tables that can be found from these.
    fn reach(self: *Fewest, start: Set) Set {
        var reached = start;
        while (true) {
            const before = reached;
            var rest = self.all.differenceWith(reached).iterator(.{});
            while (rest.next()) |table| {
                self.step_count += 1 + self.tables[table].after_all.items.len;
                if (self.tables[table].isFoundAfter(reached)) reached.set(table);
            }
            if (reached.eql(before)) return reached;
        }
    }
};

fn setOf(tables: []const usize) Set {
    var set: Set = .empty;
    for (tables) |table| set.set(table);
    return set;
}

/// How many of `tables` are read from first to last in this order.
fn countWhole(tables: []const Access, order: []const usize) usize {
    var before: Set = .empty;
    var count: usize = 0;
    for (order) |table| {
        if (!tables[table].isFoundAfter(before)) count += 1;
        before.set(table);
    }
    return count;
}

test "join_order: the written order stays unless another one reads fewer whole tables" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Way = struct { usize, []const usize };
    for ([_]struct { usize, []const Way, ?[]const usize }{
        .{ 2, &.{}, null },
        .{ 2, &.{.{ 1, &.{0} }}, null },
        .{ 2, &.{.{ 0, &.{1} }}, &.{ 1, 0 } },
        // Each can be found from the other one.
        .{ 2, &.{ .{ 0, &.{1} }, .{ 1, &.{0} } }, null },
        .{ 2, &.{ .{ 0, &.{1} }, .{ 1, &.{0} }, .{ 1, &.{} } }, &.{ 1, 0 } },
        // A table that has nothing to do with the others stays where it is, as far as it can.
        .{ 3, &.{ .{ 0, &.{1} }, .{ 1, &.{} } }, &.{ 1, 0, 2 } },
        .{ 3, &.{.{ 0, &.{2} }}, &.{ 1, 2, 0 } },
        // One that needs two others, and a circle with such a one.
        .{ 3, &.{.{ 0, &.{ 1, 2 } }}, &.{ 1, 2, 0 } },
        .{ 4, &.{ .{ 0, &.{ 1, 2 } }, .{ 1, &.{3} }, .{ 2, &.{3} }, .{ 3, &.{0} } }, &.{ 0, 3, 1, 2 } },
    }) |case| {
        const tables = try arena.alloc(Access, case[0]);
        @memset(tables, .{});
        for (case[1]) |way| try tables[way[0]].add(arena, setOf(way[1]));
        try testing.expectEqualDeep(case[2], try orderOf(arena, tables));
    }
}

test "join_order: with few tables, no other order reads fewer whole tables" {
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    var changed: usize = 0;
    for (0..500) |_| {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const count = random.intRangeAtMost(usize, 2, 6);
        const tables = try arena.alloc(Access, count);
        @memset(tables, .{});
        for (0..random.uintAtMost(usize, 2 * count)) |_| {
            var needed: Set = .empty;
            for (0..random.uintAtMost(usize, 3)) |_| needed.set(random.uintLessThan(usize, count));
            const table = random.uintLessThan(usize, count);
            needed.unset(table);
            if (needed.count() > 0 or random.uintLessThan(u8, 4) == 0) try tables[table].add(arena, needed);
        }
        var order: [6]usize = .{ 0, 1, 2, 3, 4, 5 };
        const written = countWhole(tables, order[0..count]);
        var fewest = written;
        // Heap's algorithm gives every order once.
        var turns: [6]usize = @splat(0);
        var i: usize = 1;
        while (i < count) {
            if (turns[i] == i) {
                turns[i] = 0;
                i += 1;
                continue;
            }
            std.mem.swap(usize, &order[if (i % 2 == 0) 0 else turns[i]], &order[i]);
            fewest = @min(fewest, countWhole(tables, order[0..count]));
            turns[i] += 1;
            i = 1;
        }
        const found = try orderOf(arena, tables);
        try testing.expectEqual(fewest < written, found != null);
        if (found) |chosen| {
            changed += 1;
            try testing.expectEqual(fewest, countWhole(tables, chosen));
        }
    }
    try testing.expect(changed > 100);
}

test "join_order: as many tables as there can be need no long search" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tables = try arena.alloc(Access, max_tables);
    // Each is found from the next one.
    @memset(tables, .{});
    for (tables[0 .. max_tables - 1], 1..) |*table, next| try table.add(arena, setOf(&.{next}));
    const chain = (try orderOf(arena, tables)).?;
    for (chain, 0..) |table, i| try testing.expectEqual(max_tables - 1 - i, table);
    // Pairs in which each is found from the other one, the last of them also from a constant.
    @memset(tables, .{});
    for (tables, 0..) |*table, i| try table.add(arena, setOf(&.{i ^ 1}));
    try testing.expectEqual(null, try orderOf(arena, tables));
    try tables[max_tables - 1].add(arena, .empty);
    const pairs = (try orderOf(arena, tables)).?;
    try testing.expectEqual(max_tables / 2 - 1, countWhole(tables, pairs));
    // Many ways that need two tables each. It stops in time, and what it found is no worse than the written order.
    var prng: std.Random.DefaultPrng = .init(1);
    for (tables, 0..) |*table, i| {
        table.* = .{};
        while (table.after_all.items.len < 8) {
            var needed: Set = .empty;
            for (0..3) |_| needed.set(prng.random().uintLessThan(usize, max_tables));
            needed.unset(i);
            if (needed.count() > 1) try table.add(arena, needed);
        }
    }
    var order: [max_tables]usize = undefined;
    for (&order, 0..) |*place, i| place.* = i;
    const written = countWhole(tables, &order);
    const found = (try orderOf(arena, tables)).?;
    try testing.expect(countWhole(tables, found) < written);
}
