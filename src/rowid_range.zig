//! Finds which rowids the conditions of a `WHERE` let through, so that only the rows with these are read.
//!
//! A condition limits the rowid if it compares the rowid with something that needs no value of the row: with
//! `=`, `IS`, `<`, `<=`, `>`, `>=`, `BETWEEN`, or `IN`. An `OR` does if both sides do, and an `AND` if one does. As
//! in sqlite3, a `COLLATE` around the rowid does not matter, but a `+` before it makes it another expression.
//!
//! With `=` or `IS` alone, the other side can also have values of the tables that are read before. Then it is a `Lookup`: for each row of those
//! tables, there is at most one row to read. In any other condition, a value of another table counts as one of the row.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Comparison = @import("evaluate.zig").Comparison;
const compareValues = @import("evaluate.zig").compareValues;
const convert = @import("convert.zig");
const Definition = @import("create_table.zig").Definition;
const evaluate = @import("evaluate.zig");
const Expression = @import("evaluate.zig").Expression;
const isNull = @import("compare.zig").isNull;
const resolve = @import("resolve.zig");
const Resolved = resolve.Expression;
const Value = @import("record.zig").Value;
const testing = std.testing;

const min_rowid = std.math.minInt(i64);
const max_rowid = std.math.maxInt(i64);

/// The rowids from `first` to `last`, which is not smaller. Both belong to it.
pub const Range = struct {
    first: i64,
    last: i64,

    /// Whether `rowid` is in the range.
    pub fn contains(self: Range, rowid: i64) bool {
        return rowid >= self.first and rowid <= self.last;
    }
};

/// Every rowid.
pub const everything: []const Range = &.{.{ .first = min_rowid, .last = max_rowid }};

/// Whether the expression is the rowid of the table with this index in `Query.tables`, with at most a `COLLATE` around it.
pub fn isRowid(expression: *const Resolved, table: usize) bool {
    const inner = resolve.withoutCollate(expression);
    return inner.* == .name and inner.name == .rowid and inner.name.rowid == table;
}

/// What one condition says about the rowid. A `BETWEEN` has one of these for each of its two ends.
pub const Search = struct {
    /// Which of the conditions it is from.
    condition: usize,
    /// Whether the condition says nothing else. Then it is true for every row that all its searches let through.
    is_exact: bool,
    set: Set,
    /// Whether this is a `rowid = 1` whose 1 sqlite3 puts in the place of the rowid in conditions with values of other tables.
    is_replacing: bool = false,
    timing: Timing = .with_rows,

    fn kind(self: *const Search) Set.Kind {
        const found = self.set.kind();
        // `rowid = 1 OR (rowid = 2 AND a)` is no list for sqlite3.
        return if (found == .list and !self.is_exact) .other else found;
    }

    /// When sqlite3 computes the values that the rowid is compared with. This matters only if one is refused.
    pub const Timing = enum {
        /// Before it looks for the first row.
        before_rows,
        /// Before it looks for the first row too, but only as far as it takes to tell whether the condition is true
        /// for the one rowid that there can be. `knownValue` gives that.
        for_known_value,
        /// Once it has found a first row, whatever the other conditions say about that one.
        at_first_row,
        /// For each row, like any other condition.
        with_rows,
    };
};

/// Adds what `condition` says about the rowid of the table with the index `table` to `searches`, if it says something. It has to
/// have been prepared, with the same `definitions` and `variables`, and `prepared` is the result. `is_left_join` tells
/// whether it belongs to a `LEFT JOIN`. `index` is its place among the conditions.
pub fn addSearches(arena: Allocator, definitions: []const *const Definition, variables: []const Value, table: usize, searches: *std.ArrayList(Search), condition: *const Resolved, prepared: *const Expression, is_left_join: bool, index: usize) Allocator.Error!void {
    const finder: Finder = .{ .arena = arena, .definitions = definitions, .variables = variables, .table = table, .is_left_join = is_left_join };
    const inner = resolve.withoutCollate(condition);
    if (inner.* != .between) {
        const found = try finder.find(inner) orelse return;
        return searches.append(arena, .{ .condition = index, .is_exact = found.is_exact, .set = found.set, .is_replacing = !is_left_join and isReplacing(prepared) });
    }
    const lower, const upper = try finder.ends(&inner.between);
    for ([_]?Set{ lower, upper }) |end| if (end) |set| {
        try searches.append(arena, .{ .condition = index, .is_exact = lower != null and upper != null, .set = set });
    };
}

/// Whether sqlite3 puts the constant of `rowid = constant` in the place of the rowid. It does not do so for a `CAST`, or if the values are compared with
/// another collation than `BINARY`, even if that does not matter for numbers.
fn isReplacing(prepared: *const Expression) bool {
    return switch (prepared.*) {
        .comparison => |*comparison| comparison.operator == .equal and comparison.rule.collation == .binary and comparison.left.* != .cast and comparison.right.* != .cast,
        .in => |*in| in.items.len == 1 and in.rule.collation == .binary and in.items[0] != .cast,
        else => false,
    };
}

/// Sets the `timing` of all searches of a table. If `is_backward`, the table is read from its last row.
///
/// If there is a `rowid = 1`, sqlite3 puts the 1 in the place of the rowid in the other conditions. Then no column is
/// left in them, so it computes them before the first row, in order, until one is false. If there are several, it takes
/// the last one. It does not do so for `rowid IS 1`.
///
/// Otherwise it looks for the rows with one condition: the first `IS`, or else the first list. If there is neither, it
/// takes the first for each end of a range, and computes the value for the far end later. It computes the others for
/// the rows that it finds.
pub fn setTimings(searches: []Search, is_backward: bool) void {
    if (lastEqual(searches)) |last| {
        for (searches, 0..) |*search, i| {
            search.timing = if (i == last) .before_rows else if (search.is_exact) .for_known_value else .with_rows;
        }
        return;
    }
    setFirstTimings(searches, firstOf(searches, .is), is_backward);
}

/// Like `setTimings`, but for the conditions that belong to a `LEFT JOIN`. In these, sqlite3 puts no value in the place of the rowid, so
/// `=` is like `IS`.
pub fn setLeftJoinTimings(searches: []Search, is_backward: bool) void {
    const first = for (searches) |*search| switch (search.kind()) {
        .equal, .is => break search,
        .list, .from, .to, .other => {},
    } else null;
    setFirstTimings(searches, first, is_backward);
}

/// `one` is the search for a single rowid, if there is one.
fn setFirstTimings(searches: []Search, one: ?*Search, is_backward: bool) void {
    if (one orelse firstOf(searches, .list)) |search| {
        search.timing = .before_rows;
        return;
    }
    if (firstOf(searches, if (is_backward) .to else .from)) |search| search.timing = .before_rows;
    if (firstOf(searches, if (is_backward) .from else .to)) |search| search.timing = .at_first_row;
}

/// Whether sqlite3 looks for one rowid after the other, as for `rowid IN (1, 9)`. Then it comes to all of them, even if it
/// needs only the first or last row.
pub fn areListed(searches: []const Search) bool {
    for (searches) |*search| if (search.set.isListed()) return true;
    return false;
}

/// What a condition `rowid = value` tells about the other conditions.
pub const Known = struct {
    /// Which of the conditions it is.
    condition: usize,
    /// As a column with numbers has it. If it is not an integer, there is no row at all.
    value: Value,
};

/// Computes the last `rowid = value`. Returns null if there is none.
pub fn knownValue(memory: *evaluate.Memory, searches: []const Search) evaluate.Error!?Known {
    const search = &searches[lastEqual(searches) orelse return null];
    const value = switch (search.set) {
        .comparison => |*comparison| &comparison.value,
        .in => |items| &items[0],
        .both, .either => unreachable, // These are of another kind.
    };
    return .{ .condition = search.condition, .value = try convert.applyAffinity(memory.uncounted(), try evaluate.evaluate(memory, value, &.{}), .numeric) };
}

/// A condition `rowid = value` or `rowid IS value`, where the value depends on the row of the tables before this one. So it is another rowid for
/// each of those.
pub const Lookup = struct {
    /// Which of the conditions it is.
    condition: usize,
    value: *const Expression,
    /// Whether it is written as `column = rowid`. sqlite3 looks at the column first, and comes to the rowid only after all other conditions. Of
    /// several such ones, it takes the last.
    is_late: bool,

    /// Returns null if `condition` is no such condition for the table with the index `table`. `prepared` was made from it, and `uses` are the places
    /// that it needs, in the order in which they are written. `sources` are those of all places. The other tables that it needs count as read before this one. `index` is its place among the conditions.
    pub fn of(table: usize, condition: *const Resolved, prepared: *const Expression, sources: []const evaluate.Source, uses: []const usize, index: usize) ?Lookup {
        const inner = resolve.withoutCollate(condition);
        if (inner.* != .binary or (inner.binary.operator != .equal and inner.binary.operator != .is)) return null;
        // `rowid IS NULL` and `rowid IS TRUE` are no comparisons.
        if (prepared.* != .comparison) return null;
        const is_left = isRowid(inner.binary.left, table);
        if (!is_left and !isRowid(inner.binary.right, table)) return null;
        // The rowid itself is the first or the last of `uses`.
        const others = if (is_left) uses[1..] else uses[0 .. uses.len - 1];
        // A constant is for a `Search`.
        if (others.len == 0) return null;
        for (others) |place| if (sources[place].table() == table) return null;
        const other = resolve.withoutCollate(if (is_left) inner.binary.right else inner.binary.left);
        const is_column = other.* == .name and (other.name == .column or other.name == .rowid);
        return .{ .condition = index, .value = if (is_left) prepared.comparison.right else prepared.comparison.left, .is_late = !is_left and is_column };
    }

    /// Whether sqlite3 comes to this one before `other`.
    fn isBefore(self: Lookup, other: Lookup) bool {
        if (self.is_late != other.is_late) return other.is_late;
        return (self.condition < other.condition) != self.is_late;
    }

    /// Computes the rowid for `row`, which has the values of the tables before this one. Returns null if there is no such rowid. Nothing stays
    /// in `memory`.
    pub fn find(self: Lookup, memory: *evaluate.Memory, row: []const Value) evaluate.Error!?i64 {
        const range = try computed(memory, .equal, self.value, row) orelse return null;
        return range.first;
    }
};

/// Which conditions sqlite3 finds the rows of a table with.
pub const Way = union(enum) {
    /// Those that compare the rowid with constants, if there are any. Each `Lookup` is like any other condition.
    searches,
    /// This one alone. All others are computed for the row that it finds.
    lookup: Lookup,
    /// There is a `rowid = 1`, and sqlite3 puts the 1 in the place of the rowid in the other conditions. So it computes every `Lookup` before it looks
    /// for the row.
    known,

    /// Takes all that the conditions say about the rowid of one table.
    ///
    /// sqlite3 takes the first condition that lets only one rowid through, whatever it has to compute for it. Only with a constant beside `=` it is
    /// another way, as `Search.is_replacing` tells.
    pub fn of(searches: []const Search, lookups: []const Lookup) Way {
        if (lookups.len == 0) return .searches;
        for (searches) |*search| if (search.is_replacing) return .known;
        var first = lookups[0];
        for (lookups[1..]) |lookup| if (lookup.isBefore(first)) {
            first = lookup;
        };
        for (searches) |*search| switch (search.kind()) {
            .equal, .is => if (first.is_late or search.condition < first.condition) return .searches,
            .list, .from, .to, .other => {},
        };
        return .{ .lookup = first };
    }
};

fn lastEqual(searches: []const Search) ?usize {
    var i = searches.len;
    while (i > 0) {
        i -= 1;
        if (searches[i].kind() == .equal) return i;
    }
    return null;
}

fn firstOf(searches: []Search, kind: Set.Kind) ?*Search {
    for (searches) |*search| if (search.kind() == kind) return search;
    return null;
}

/// Rowids that depend on values that are computed only when the statement runs.
pub const Set = union(enum) {
    comparison: Compared,
    /// Those that are equal to one of these.
    in: []const Expression,
    both: *const [2]Set,
    either: *const [2]Set,

    /// `rowid operator value`
    const Compared = struct { operator: Comparison, value: Expression };

    const Kind = enum {
        equal,
        is,
        /// An `IN`, or an `OR` that sqlite3 turns into one.
        list,
        from,
        to,
        /// Any other `OR`. The value on its right side is not needed for a row for which the left side is true.
        other,
    };

    fn kind(self: Set) Kind {
        return switch (self) {
            .comparison => |comparison| switch (comparison.operator) {
                .equal => .equal,
                .is => .is,
                .greater, .greater_equal => .from,
                .less, .less_equal => .to,
                .not_equal, .is_not => unreachable, // `Finder` makes no set for these.
            },
            // For sqlite3, `rowid IN (1)` is the same as `rowid = 1`.
            .in => |items| if (items.len == 1) .equal else .list,
            .both => .other,
            .either => |sides| if (sides[0].isEqualities() and sides[1].isEqualities()) .list else .other,
        };
    }

    fn isListed(self: Set) bool {
        return switch (self) {
            .comparison => |comparison| comparison.operator == .equal or comparison.operator == .is,
            .in => true,
            .both => |sides| sides[0].isListed() or sides[1].isListed(),
            .either => |sides| sides[0].isListed() and sides[1].isListed(),
        };
    }

    /// Whether this is `rowid = value`, or some of them with an `OR` in between.
    fn isEqualities(self: Set) bool {
        return switch (self) {
            .either => |sides| sides[0].isEqualities() and sides[1].isEqualities(),
            .comparison, .in => self.kind() == .equal,
            .both => false,
        };
    }

    /// Computes the values and returns the rowids in ascending order. There is at least one other rowid between any
    /// two ranges. Nothing stays in `memory`. The caller frees the result with `gpa`. A set can be
    /// deep with a long list at its end, so the ranges of its parts are not kept.
    pub fn ranges(self: Set, gpa: Allocator, memory: *evaluate.Memory) evaluate.Error![]const Range {
        switch (self) {
            .comparison => |*comparison| {
                const range = try computed(memory, comparison.operator, &comparison.value, &.{});
                return gpa.dupe(Range, if (range) |found| &.{found} else &.{});
            },
            .in => |items| {
                var found: std.ArrayList(Range) = try .initCapacity(gpa, items.len);
                errdefer found.deinit(gpa);
                for (items) |*item| {
                    if (try computed(memory, .equal, item, &.{})) |range| found.appendAssumeCapacity(range);
                }
                return merge(gpa, &found);
            },
            .both, .either => |sides| {
                const left = try sides[0].ranges(gpa, memory);
                defer gpa.free(left);
                const right = try sides[1].ranges(gpa, memory);
                defer gpa.free(right);
                return if (self == .both) intersect(gpa, left, right) else unite(gpa, left, right);
            },
        }
    }
};

/// `compared` with the value of `expression` for `row`. Nothing stays in `memory`.
fn computed(memory: *evaluate.Memory, operator: Comparison, expression: *const Expression, row: []const Value) evaluate.Error!?Range {
    var inner = memory.inner();
    defer inner.deinit();
    return compared(inner.uncounted(), operator, try evaluate.evaluate(&inner, expression, row));
}

/// The rowids for which `rowid operator value` is true. They always follow each other. Returns null if there are none.
///
/// The rowid is an INTEGER column, so text that is all number counts as that number. Any other text and every blob come
/// after all numbers.
fn compared(arena: Allocator, operator: Comparison, value: Value) Allocator.Error!?Range {
    // The rowid is never NULL, so this holds for `IS` too.
    if (isNull(value)) return null;
    const number = try convert.applyAffinity(arena, value, .numeric);
    // null if there is no such rowid.
    const at_least: ?i64 = firstAtLeast(number);
    const at_most: ?i64 = lastAtMost(number);
    const first: i64, const last: i64 = switch (operator) {
        .equal, .is => .{ at_least orelse return null, at_most orelse return null },
        .greater_equal => .{ at_least orelse return null, max_rowid },
        .less_equal => .{ min_rowid, at_most orelse return null },
        .greater => .{ if (at_most) |below| std.math.add(i64, below, 1) catch return null else min_rowid, max_rowid },
        .less => .{ min_rowid, if (at_least) |above| std.math.sub(i64, above, 1) catch return null else max_rowid },
        .not_equal, .is_not => unreachable, // `Finder` makes no set for these.
    };
    return if (first <= last) .{ .first = first, .last = last } else null;
}

fn firstAtLeast(number: Value) ?i64 {
    return switch (number) {
        .null => unreachable,
        .integer => |integer| integer,
        .real => |real| if (real >= 0x1p63) null else if (real < -0x1p63) min_rowid else @ceil(real),
        .text, .blob => null,
    };
}

fn lastAtMost(number: Value) ?i64 {
    return switch (number) {
        .null => unreachable,
        .integer => |integer| integer,
        .real => |real| if (real >= 0x1p63) max_rowid else if (real < -0x1p63) null else @floor(real),
        .text, .blob => max_rowid,
    };
}

/// The rowids that are in one of the two. The caller frees the result.
fn unite(gpa: Allocator, a: []const Range, b: []const Range) Allocator.Error![]const Range {
    var all: std.ArrayList(Range) = try .initCapacity(gpa, a.len + b.len);
    errdefer all.deinit(gpa);
    all.appendSliceAssumeCapacity(a);
    all.appendSliceAssumeCapacity(b);
    return merge(gpa, &all);
}

/// Sorts the ranges of `list`, and joins those with no other rowid between them. The result is in the form that `Set.ranges` returns. Takes the memory of
/// `list` if there is no error.
pub fn merge(gpa: Allocator, list: *std.ArrayList(Range)) Allocator.Error![]const Range {
    const ranges = list.items;
    if (ranges.len == 0) return list.toOwnedSlice(gpa);
    std.mem.sortUnstable(Range, ranges, {}, struct {
        fn isBefore(_: void, a: Range, b: Range) bool {
            return a.first < b.first;
        }
    }.isBefore);
    var len: usize = 1;
    for (ranges[1..]) |range| {
        const previous = &ranges[len - 1];
        if (range.first <= previous.last +| 1) {
            previous.last = @max(previous.last, range.last);
        } else {
            ranges[len] = range;
            len += 1;
        }
    }
    list.shrinkRetainingCapacity(len);
    return list.toOwnedSlice(gpa);
}

/// The rowids that are in both. `a` and `b` are in the form that `Set.ranges` returns, and so is the result. The caller frees it.
pub fn intersect(gpa: Allocator, a: []const Range, b: []const Range) Allocator.Error![]const Range {
    var shared: std.ArrayList(Range) = .empty;
    errdefer shared.deinit(gpa);
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len and j < b.len) {
        const first = @max(a[i].first, b[j].first);
        const last = @min(a[i].last, b[j].last);
        if (first <= last) try shared.append(gpa, .{ .first = first, .last = last });
        if (a[i].last < b[j].last) i += 1 else j += 1;
    }
    return shared.toOwnedSlice(gpa);
}

const Finder = struct {
    arena: Allocator,
    definitions: []const *const Definition,
    variables: []const Value,
    /// The index of the table whose rowid is looked for.
    table: usize,
    /// Whether the condition belongs to a `LEFT JOIN`.
    is_left_join: bool,

    const Found = struct {
        /// Has every rowid for which the condition can be true.
        set: Set,
        /// Whether the condition is true for all of them.
        is_exact: bool,
    };

    /// Returns null if the condition says nothing about the rowid. A tree can be deep and this calls itself, so the
    /// result is in the arena and not on the stack, and all other work is left to others.
    fn find(self: Finder, condition: *const Resolved) Allocator.Error!?*const Found {
        const inner = resolve.withoutCollate(condition);
        switch (inner.*) {
            .binary => |*binary| {
                if (binary.operator != .@"and" and binary.operator != .@"or") return self.findComparison(binary);
                const left = try self.find(binary.left);
                const right = try self.find(binary.right);
                return self.join(if (binary.operator == .@"and") .both else .either, left, right);
            },
            .between => |*between| return self.findBetween(between),
            .in => |*in| return self.exact(try self.list(in)),
            else => return null,
        }
    }

    fn findComparison(self: Finder, binary: *const Resolved.Binary) Allocator.Error!?*const Found {
        return self.exact(try self.comparison(binary));
    }

    fn findBetween(self: Finder, between: *const Resolved.Between) Allocator.Error!?*const Found {
        const lower, const upper = try self.ends(between);
        return self.join(.both, try self.exact(lower), try self.exact(upper));
    }

    fn exact(self: Finder, set: ?Set) Allocator.Error!?*const Found {
        return self.keep(.{ .set = set orelse return null, .is_exact = true });
    }

    fn keep(self: Finder, found: Found) Allocator.Error!*const Found {
        const created = try self.arena.create(Found);
        created.* = found;
        return created;
    }

    fn join(self: Finder, operator: enum { both, either }, left: ?*const Found, right: ?*const Found) Allocator.Error!?*const Found {
        if (left == null or right == null) {
            if (operator == .either) return null;
            const only = left orelse right orelse return null;
            return self.keep(.{ .set = only.set, .is_exact = false });
        }
        const sides = try self.arena.create([2]Set);
        sides.* = .{ left.?.set, right.?.set };
        return self.keep(.{
            .set = switch (operator) {
                .both => .{ .both = sides },
                .either => .{ .either = sides },
            },
            .is_exact = left.?.is_exact and right.?.is_exact,
        });
    }

    fn comparison(self: Finder, binary: *const Resolved.Binary) Allocator.Error!?Set {
        const operator: Comparison = switch (binary.operator) {
            .equal => .equal,
            // `rowid IS TRUE` asks whether the rowid is not 0.
            .is => if (evaluate.writtenTruth(binary.right) == null) .is else return null,
            .less => .less,
            .less_equal => .less_equal,
            .greater => .greater,
            .greater_equal => .greater_equal,
            else => return null,
        };
        if (isRowid(binary.left, self.table)) return self.compareWith(operator, binary.right);
        if (isRowid(binary.right, self.table)) return self.compareWith(switch (operator) {
            .less => .greater,
            .less_equal => .greater_equal,
            .greater => .less,
            .greater_equal => .less_equal,
            else => operator,
        }, binary.left);
        return null;
    }

    fn compareWith(self: Finder, operator: Comparison, other: *const Resolved) Allocator.Error!?Set {
        return .{ .comparison = .{ .operator = operator, .value = try self.constant(other) orelse return null } };
    }

    /// The sets for the lower and the upper end.
    fn ends(self: Finder, between: *const Resolved.Between) Allocator.Error![2]?Set {
        if (!isRowid(between.value, self.table)) return .{ null, null };
        return .{ try self.compareWith(.greater_equal, between.lower), try self.compareWith(.less_equal, between.upper) };
    }

    fn list(self: Finder, in: *const Resolved.In) Allocator.Error!?Set {
        if (!isRowid(in.value, self.table)) return null;
        const items = try self.arena.alloc(Expression, in.items.len);
        for (items, in.items) |*item, *resolved| item.* = try self.constant(resolved) orelse return null;
        return .{ .in = items };
    }

    /// Returns null if the expression needs a value of the row.
    fn constant(self: Finder, resolved: *const Resolved) Allocator.Error!?Expression {
        var preparer: evaluate.Preparer = .{ .arena = self.arena, .definitions = self.definitions, .variables = self.variables, .is_outer_join = self.is_left_join };
        const expression = preparer.prepare(resolved) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            // The whole condition was not refused, so this is in a part of it whose value does not matter.
            else => return null,
        };
        return if (preparer.columns.items.len == 0) expression else null;
    }
};

fn expectRanges(expected: []const Range, set: Set) !void {
    var budget: evaluate.Budget = .{ .gpa = testing.allocator };
    var memory: evaluate.Memory = .init(&budget);
    defer memory.deinit();
    const ranges = try set.ranges(testing.allocator, &memory);
    defer testing.allocator.free(ranges);
    try testing.expectEqualDeep(expected, ranges);
}

test "rowid_range: a range has the rowids for which the comparison is true" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const values = [_]Value{
        .null,                              .{ .integer = 0 },              .{ .integer = 3 },                 .{ .integer = min_rowid }, .{ .integer = max_rowid },
        .{ .real = -0.0 },                  .{ .real = 2.0 },               .{ .real = 1.5 },                  .{ .real = -1.5 },         .{ .real = 5e-324 },
        .{ .real = -0x1p63 },               .{ .real = 0x1p63 },            .{ .real = -0x1.8p63 },            .{ .real = 1e300 },        .{ .real = std.math.inf(f64) },
        .{ .real = -std.math.inf(f64) },    .{ .real = std.math.nan(f64) }, .{ .real = 0x1.fffffffffffffp62 }, .{ .text = "1" },          .{ .text = " 2.0 " },
        .{ .text = "1.5" },                 .{ .text = "1x" },              .{ .text = "" },                   .{ .text = "a" },          .{ .text = "-9223372036854775808" },
        .{ .text = "9223372036854775808" }, .{ .blob = "" },                .{ .blob = "1" },
    };
    const rowids = [_]i64{ min_rowid, min_rowid + 1, -3, -2, -1, 0, 1, 2, 3, 4, 0x1.fffffffffffffp62 - 1, 0x1.fffffffffffffp62, 0x1.fffffffffffffp62 + 1, max_rowid - 1, max_rowid };
    for (values) |value| for ([_]Comparison{ .equal, .is, .less, .less_equal, .greater, .greater_equal }) |operator| {
        const range = try compared(arena, operator, value);
        for (rowids) |rowid| {
            errdefer std.debug.print("{d} {t} {any}: {any}\n", .{ rowid, operator, value, range });
            const is_true = try compareValues(arena, operator, .{ .integer = rowid }, value, .{ .conversion = .numeric }) orelse false;
            try testing.expectEqual(is_true, if (range) |found| found.contains(rowid) else false);
        }
    };
}

test "rowid_range: sets are sorted, joined, and cut" {
    const one: Set = .{ .in = &.{ .{ .constant = .{ .integer = 9 } }, .{ .constant = .{ .integer = 2 } }, .{ .constant = .null }, .{ .constant = .{ .integer = 1 } }, .{ .constant = .{ .real = 9 } } } };
    try expectRanges(&.{ .{ .first = 1, .last = 2 }, .{ .first = 9, .last = 9 } }, one);
    const from: Set = .{ .comparison = .{ .operator = .greater, .value = .{ .constant = .{ .integer = 1 } } } };
    const to: Set = .{ .comparison = .{ .operator = .less_equal, .value = .{ .constant = .{ .integer = 5 } } } };
    try expectRanges(&.{ .{ .first = 2, .last = 2 }, .{ .first = 9, .last = 9 } }, .{ .both = &.{ one, from } });
    try expectRanges(&.{ .{ .first = 2, .last = 2 }, .{ .first = 9, .last = 9 } }, .{ .both = &.{ from, one } });
    try expectRanges(&.{ .{ .first = min_rowid, .last = 5 }, .{ .first = 9, .last = 9 } }, .{ .either = &.{ one, to } });
    try expectRanges(everything, .{ .either = &.{ from, to } });
    try expectRanges(&.{.{ .first = 2, .last = 5 }}, .{ .both = &.{ from, to } });
    try expectRanges(&.{}, .{ .both = &.{ .{ .in = &.{} }, to } });
    try expectRanges(&.{}, .{ .in = &.{} });
    // Nothing overflows next to the largest rowid.
    const edges: Set = .{ .in = &.{ .{ .constant = .{ .integer = max_rowid } }, .{ .constant = .{ .integer = max_rowid - 1 } }, .{ .constant = .{ .integer = min_rowid } } } };
    try expectRanges(&.{ .{ .first = min_rowid, .last = min_rowid }, .{ .first = max_rowid - 1, .last = max_rowid } }, edges);
    try expectRanges(&.{ .{ .first = min_rowid, .last = 5 }, .{ .first = max_rowid - 1, .last = max_rowid } }, .{ .either = &.{ edges, to } });
}

test "rowid_range: a long list below many conditions is not kept once for each of them" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const items = try arena.alloc(Expression, 1000);
    for (items, 0..) |*item, i| item.* = .{ .constant = .{ .integer = @intCast(2 * i) } };
    const from: Set = .{ .comparison = .{ .operator = .greater_equal, .value = .{ .constant = .{ .integer = 0 } } } };
    const one: Set = .{ .comparison = .{ .operator = .equal, .value = .{ .constant = .{ .integer = 0 } } } };
    var set: Set = .{ .in = items };
    for (0..1000) |i| {
        const sides = try arena.create([2]Set);
        sides.* = .{ set, if (i % 2 == 0) from else one };
        set = if (i % 2 == 0) .{ .both = sides } else .{ .either = sides };
    }
    var debug: std.heap.DebugAllocator(.{ .enable_memory_limit = true }) = .init;
    defer testing.expect(debug.deinit() == .ok) catch @panic("a list was not freed");
    debug.requested_memory_limit = 20 * items.len * @sizeOf(Range);
    var budget: evaluate.Budget = .{ .gpa = testing.allocator };
    var memory: evaluate.Memory = .init(&budget);
    defer memory.deinit();
    const ranges = try set.ranges(debug.allocator(), &memory);
    defer debug.allocator().free(ranges);
    try testing.expectEqual(items.len, ranges.len);
}

test "rowid_range: the timing follows the condition that sqlite3 looks for rows with" {
    const value: Expression = .{ .constant = .{ .integer = 1 } };
    const equal: Set = .{ .comparison = .{ .operator = .equal, .value = value } };
    const list: Set = .{ .in = &.{ value, value } };
    const from: Set = .{ .comparison = .{ .operator = .greater, .value = value } };
    const to: Set = .{ .comparison = .{ .operator = .less, .value = value } };
    const is: Set = .{ .comparison = .{ .operator = .is, .value = value } };
    const equalities: Set = .{ .either = &.{ equal, .{ .either = &.{ equal, .{ .in = &.{value} } } } } };
    const ranges: Set = .{ .either = &.{ equal, from } };
    for ([_]struct { []const Set, bool, []const Search.Timing }{
        .{ &.{ from, list, equal, equal }, false, &.{ .for_known_value, .for_known_value, .for_known_value, .before_rows } },
        .{ &.{ from, .{ .in = &.{value} } }, false, &.{ .for_known_value, .before_rows } },
        .{ &.{ ranges, equalities, is, equal }, false, &.{ .for_known_value, .for_known_value, .for_known_value, .before_rows } },
        .{ &.{ from, list, is, is }, false, &.{ .with_rows, .with_rows, .before_rows, .with_rows } },
        .{ &.{ from, list, list }, false, &.{ .with_rows, .before_rows, .with_rows } },
        .{ &.{ from, equalities }, false, &.{ .with_rows, .before_rows } },
        .{ &.{ ranges, to, from }, false, &.{ .with_rows, .at_first_row, .before_rows } },
        .{ &.{ .{ .either = &.{ equal, is } }, .{ .either = &.{ equal, list } } }, false, &.{ .with_rows, .with_rows } },
        .{ &.{ to, from, from, to }, false, &.{ .at_first_row, .before_rows, .with_rows, .with_rows } },
        .{ &.{ to, from, from, to }, true, &.{ .before_rows, .at_first_row, .with_rows, .with_rows } },
        .{ &.{to}, false, &.{.at_first_row} },
        .{ &.{}, false, &.{} },
    }) |case| {
        var searches: [4]Search = undefined;
        const used = searches[0..case[0].len];
        for (used, case[0]) |*search, set| search.* = .{ .condition = 0, .is_exact = true, .set = set };
        setTimings(used, case[1]);
        for (used, case[2]) |search, timing| try testing.expectEqual(timing, search.timing);
    }
}

test "rowid_range: an OR with an AND that needs more than the rowid is no list" {
    const value: Expression = .{ .constant = .{ .integer = 1 } };
    const equal: Set = .{ .comparison = .{ .operator = .equal, .value = value } };
    for ([_]bool{ true, false }, [_]Search.Timing{ .before_rows, .with_rows }) |is_exact, timing| {
        var searches = [_]Search{.{ .condition = 0, .is_exact = is_exact, .set = .{ .either = &.{ equal, equal } } }};
        setTimings(&searches, false);
        try testing.expectEqual(timing, searches[0].timing);
    }
}

test "rowid_range: in the conditions of a LEFT JOIN, an equal rowid is not put into the others" {
    const value: Expression = .{ .constant = .{ .integer = 1 } };
    const equal: Set = .{ .comparison = .{ .operator = .equal, .value = value } };
    const is: Set = .{ .comparison = .{ .operator = .is, .value = value } };
    const list: Set = .{ .in = &.{ value, value } };
    const from: Set = .{ .comparison = .{ .operator = .greater, .value = value } };
    const to: Set = .{ .comparison = .{ .operator = .less, .value = value } };
    for ([_]struct { []const Set, bool, []const Search.Timing }{
        .{ &.{ from, list, equal, equal }, false, &.{ .with_rows, .with_rows, .before_rows, .with_rows } },
        .{ &.{ list, is, equal }, false, &.{ .with_rows, .before_rows, .with_rows } },
        .{ &.{ from, list, list }, false, &.{ .with_rows, .before_rows, .with_rows } },
        .{ &.{ to, from, to }, false, &.{ .at_first_row, .before_rows, .with_rows } },
        .{ &.{ to, from }, true, &.{ .before_rows, .at_first_row } },
        .{ &.{}, false, &.{} },
    }) |case| {
        var searches: [4]Search = undefined;
        const used = searches[0..case[0].len];
        for (used, case[0]) |*search, set| search.* = .{ .condition = 0, .is_exact = true, .set = set };
        setLeftJoinTimings(used, case[1]);
        for (used, case[2]) |search, timing| try testing.expectEqual(timing, search.timing);
    }
}

test "rowid_range: the first condition for a single rowid finds the row" {
    const value: Expression = .{ .constant = .{ .integer = 1 } };
    const equal: Set = .{ .comparison = .{ .operator = .equal, .value = value } };
    const is: Set = .{ .comparison = .{ .operator = .is, .value = value } };
    const from: Set = .{ .comparison = .{ .operator = .greater, .value = value } };
    const list: Set = .{ .in = &.{ value, value } };
    const Case = struct {
        /// By the places of the conditions. null for one that is a lookup.
        sets: []const ?Set,
        /// Those of the lookups that are written as `column = rowid`.
        late: []const usize = &.{},
        is_replacing: bool = false,
        /// The place of the lookup that finds the row.
        expected: union(enum) { searches, known, lookup: usize },
    };
    for ([_]Case{
        .{ .sets = &.{from}, .expected = .searches },
        .{ .sets = &.{ null, null }, .expected = .{ .lookup = 0 } },
        .{ .sets = &.{ from, list, null }, .expected = .{ .lookup = 2 } },
        .{ .sets = &.{ null, null, null }, .late = &.{0}, .expected = .{ .lookup = 1 } },
        .{ .sets = &.{ null, null }, .late = &.{ 0, 1 }, .expected = .{ .lookup = 1 } },
        .{ .sets = &.{ is, null }, .expected = .searches },
        .{ .sets = &.{ null, is }, .expected = .{ .lookup = 0 } },
        .{ .sets = &.{ null, is }, .late = &.{0}, .expected = .searches },
        .{ .sets = &.{ null, equal }, .is_replacing = true, .expected = .known },
        .{ .sets = &.{ is, null, equal }, .is_replacing = true, .expected = .known },
        .{ .sets = &.{ null, equal }, .expected = .{ .lookup = 0 } },
        .{ .sets = &.{ equal, null }, .expected = .searches },
        .{ .sets = &.{ null, equal }, .late = &.{0}, .expected = .searches },
    }) |case| {
        var searches: [3]Search = undefined;
        var lookups: [3]Lookup = undefined;
        var search_count: usize = 0;
        var lookup_count: usize = 0;
        for (case.sets, 0..) |maybe_set, i| if (maybe_set) |set| {
            searches[search_count] = .{ .condition = i, .is_exact = true, .set = set, .is_replacing = case.is_replacing and set.kind() == .equal };
            search_count += 1;
        } else {
            lookups[lookup_count] = .{ .condition = i, .value = &value, .is_late = std.mem.findScalar(usize, case.late, i) != null };
            lookup_count += 1;
        };
        const way: Way = .of(searches[0..search_count], lookups[0..lookup_count]);
        try testing.expectEqualStrings(@tagName(case.expected), @tagName(way));
        if (way == .lookup) try testing.expectEqual(case.expected.lookup, way.lookup.condition);
    }
}
