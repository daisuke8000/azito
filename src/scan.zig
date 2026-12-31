//! Gives the rows of a table for which the `WHERE` of a statement is true, one by one. `query.zig` makes the answer from them.
//!
//! This is the only place that knows where the rows come from: which table is read, in which direction, and which rowids are
//! looked for. What is done with the rows sees each one only as a list of values. Those that the conditions need are there when
//! the row is given. The others are read when `Scan.read` asks for them, so nothing is read for a row that is left out before.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Column = @import("create_table.zig").Column;
const Cursor = @import("database.zig").Cursor;
const Definition = @import("create_table.zig").Definition;
const Entry = @import("schema.zig").Entry;
const evaluate = @import("evaluate.zig");
const Expression = @import("evaluate.zig").Expression;
const missingValue = @import("default_value.zig").missingValue;
const record = @import("record.zig");
const resolve = @import("resolve.zig");
const rowid_range = @import("rowid_range.zig");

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
    /// The others.
    by_row: []const Expression,
    /// What `by_row` say about the rowid. Empty if they do not limit it.
    searches: []rowid_range.Search,
    /// What `by_row` need.
    needs: Needs,

    /// `conditions` are those between the outer `AND`s of the `WHERE`. `rows` has prepared nothing before. Adds the values that
    /// they need to it.
    pub fn init(arena: Allocator, rows: *evaluate.Preparer, conditions: []const *const resolve.Expression) evaluate.PrepareError!Conditions {
        var constant: std.ArrayList(Expression) = .empty;
        var by_row: std.ArrayList(Expression) = .empty;
        var searches: std.ArrayList(rowid_range.Search) = .empty;
        for (conditions) |condition| {
            const prepared = try rows.prepareCondition(condition);
            if (prepared.is_constant) {
                try constant.append(arena, prepared.expression);
                continue;
            }
            try rowid_range.addSearches(arena, rows.definition, rows.variables, &searches, condition, by_row.items.len);
            try by_row.append(arena, prepared.expression);
        }
        return .{
            .constant = constant.items,
            .by_row = by_row.items,
            .searches = searches.items,
            .needs = try .init(arena, rows.definition, rows.columns.items, 0, rows.columns.items.len),
        };
    }
};

/// Which rows to give, and how to find them. It does not change while a `Scan` uses it.
pub const Plan = struct {
    /// null if there is no `FROM`.
    table: ?*const Entry,
    conditions: Conditions,
    /// Whether the table is read from its last row to its first.
    is_backward: bool,
    /// How many values all expressions of the statement need from a row.
    value_count: usize,

    /// Sets when the values in `conditions.searches` are computed, which depends on the direction.
    pub fn init(table: ?*const Entry, conditions: Conditions, is_backward: bool, value_count: usize) Plan {
        rowid_range.setTimings(conditions.searches, is_backward);
        return .{ .table = table, .conditions = conditions, .is_backward = is_backward, .value_count = value_count };
    }
};

/// The errors of finding a row and computing its conditions.
pub const Error = Cursor.Error || evaluate.Error;

/// Gives the rows of a `Plan`. Call `start` once, and then `next` for each row. After an error, only `deinit` can be called.
pub const Scan = struct {
    plan: *const Plan,
    /// null if there is no `FROM`.
    cursor: ?Cursor,
    /// Whether something of a row is still needed after the next one was read. Then each row adds to what the statement can hold.
    keeps_rows: bool,
    /// Owns `walk` and `conditions`.
    arena: std.heap.ArenaAllocator,
    /// Whether the first row was asked for.
    is_started: bool = false,
    /// Where the rows are, if the conditions limit the rowid. It is there from `start` on.
    walk: ?Walk = null,
    /// Whether the conditions without a column leave out every row.
    has_no_rows: bool = false,
    /// Those of `Conditions.by_row` that are not known to be true for all rows of `walk`.
    conditions: []const Expression = &.{},
    /// The reason to refuse the statement if `walk` finds a row.
    first_row_error: ?evaluate.Error = null,

    /// Takes `cursor`, which has not been moved yet and is on `plan.table`. Reads and computes nothing.
    pub fn init(gpa: Allocator, plan: *const Plan, cursor: ?Cursor, keeps_rows: bool) Scan {
        return .{ .plan = plan, .cursor = cursor, .keeps_rows = keeps_rows, .arena = .init(gpa) };
    }

    /// Frees the memory and the cursor.
    pub fn deinit(self: *Scan) void {
        if (self.cursor) |*cursor| cursor.deinit();
        self.arena.deinit();
        self.* = undefined;
    }

    /// Computes what does not depend on a row. No row is read.
    pub fn start(self: *Scan, memory: *evaluate.Memory) Error!void {
        self.has_no_rows = !try areTrue(memory, self.plan.conditions.constant, &.{});
        if (!self.has_no_rows) try self.startWalk(memory);
    }

    /// Moves to the next row for which the conditions are true. Returns room for all of its values, with those that the
    /// conditions need. `memory` owns them, and forgets the previous row.
    pub fn next(self: *Scan, memory: *evaluate.Memory) Error!?[]record.Value {
        while (try self.advance()) if (try self.readConditions(memory)) |values| {
            if (self.keeps_rows) memory.budget.allow(allowance_per_row);
            return values;
        };
        return null;
    }

    /// Reads the values in `needs` from the current row to their places in `values`. They are valid until `memory` is reset
    /// or the next call of `next`. Without a table, this does nothing.
    ///
    /// Every value that is read from the table comes through here, so that it adds to what the statement can hold before anything
    /// copies it.
    pub fn read(self: *Scan, memory: *evaluate.Memory, needs: *const Needs, values: []record.Value) Cursor.Error!void {
        const cursor = if (self.cursor) |*cursor| cursor else return;
        try needs.read(memory.uncounted(), cursor, values);
        if (!self.keeps_rows) return;
        for (needs.stored) |stored| memory.budget.allow(allowance_per_value +| switch (values[stored.place]) {
            .text, .blob => |content| allowed_copies *| content.len,
            .null, .integer, .real => 0,
        });
    }

    /// Computes which rowids the conditions let through, if they limit them.
    fn startWalk(self: *Scan, memory: *evaluate.Memory) Error!void {
        const arena = memory.uncounted();
        const plan = self.plan;
        self.conditions = plan.conditions.by_row;
        if (plan.conditions.searches.len == 0) return;
        const is_decided = try arena.alloc(bool, plan.conditions.by_row.len);
        @memset(is_decided, false);
        for (plan.conditions.searches) |*search| is_decided[search.condition] = search.is_exact;
        const gpa = memory.budget.gpa;
        var ranges: []const rowid_range.Range = try gpa.dupe(rowid_range.Range, rowid_range.everything);
        defer gpa.free(ranges);
        for (plan.conditions.searches) |*search| {
            if (search.timing == .before_rows) try limitTo(gpa, &ranges, try search.set.ranges(gpa, memory));
        }
        if (try rowid_range.knownValue(memory, plan.conditions.searches)) |known| {
            // These need no other value of the row.
            const values = try arena.alloc(record.Value, plan.value_count);
            values[plan.conditions.needs.rowid_place.?] = known.value;
            for (plan.conditions.by_row, is_decided, 0..) |*condition, is_exact, i| {
                if (i == known.condition or !is_exact or try evaluate.isTrue(memory, condition, values)) continue;
                gpa.free(ranges);
                ranges = &.{};
                break;
            }
        }
        for (plan.conditions.searches) |*search| {
            if (search.timing != .at_first_row and search.timing != .with_rows) continue;
            const found = search.set.ranges(gpa, memory) catch |err| {
                if (err == error.OutOfMemory) return err;
                if (search.timing == .at_first_row) self.first_row_error = err;
                // It is computed again for each row, as the other conditions are.
                is_decided[search.condition] = false;
                continue;
            };
            try limitTo(gpa, &ranges, found);
        }
        const kept = self.arena.allocator();
        var conditions: std.ArrayList(Expression) = .empty;
        for (plan.conditions.by_row, is_decided) |condition, is_known| if (!is_known) try conditions.append(kept, condition);
        self.conditions = conditions.items;
        self.walk = .{ .ranges = try kept.dupe(rowid_range.Range, ranges), .is_backward = plan.is_backward };
        // A list can be long, so do not hold what it took to compute it.
        memory.reset(.free_all);
    }

    /// Leaves only what is also in `found` in `ranges`, and frees `found`. There can be many conditions beside a long list, so
    /// the ranges before each of them are not kept.
    fn limitTo(gpa: Allocator, ranges: *[]const rowid_range.Range, found: []const rowid_range.Range) Allocator.Error!void {
        defer gpa.free(found);
        const shared = try rowid_range.intersect(gpa, ranges.*, found);
        gpa.free(ranges.*);
        ranges.* = shared;
    }

    /// Moves to the next row to read. Without a table, there is one row that has no values.
    fn advance(self: *Scan) Error!bool {
        const is_first = !self.is_started;
        self.is_started = true;
        if (self.has_no_rows) return false;
        const cursor = if (self.cursor) |*cursor| cursor else return is_first;
        if (self.walk) |*walk| {
            if (!try walk.next(cursor)) return false;
            return self.first_row_error orelse true;
        }
        if (self.plan.is_backward) return if (is_first) cursor.last() else cursor.previous();
        return if (is_first) cursor.first() else cursor.next();
    }

    /// Forgets the previous row. Returns room for the values of the current one, with those that the conditions
    /// need. Returns null if a condition is not true.
    fn readConditions(self: *Scan, memory: *evaluate.Memory) Error!?[]record.Value {
        memory.reset(.{ .retain_with_limit = retained_size });
        const values = try memory.uncounted().alloc(record.Value, self.plan.value_count);
        try self.read(memory, &self.plan.conditions.needs, values);
        return if (try areTrue(memory, self.conditions, values)) values else null;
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
    /// In the order in which they are in the content of the row.
    stored: []const Stored,
    /// The place of the rowid, if it is needed.
    rowid_place: ?usize,

    /// Nothing has to be read.
    pub const none: Needs = .{ .stored = &.{}, .rowid_place = null };

    const Stored = struct {
        /// Which value of the content it is, counting from 0.
        position: usize,
        place: usize,
        column: *const Column,
    };

    /// For the places from `start` to `end`. `sources` are those of all places.
    pub fn init(arena: Allocator, definition: ?*const Definition, sources: []const evaluate.Source, start: usize, end: usize) Allocator.Error!Needs {
        var stored: std.ArrayList(Stored) = .empty;
        var rowid_place: ?usize = null;
        for (sources[start..end], start..) |source, place| switch (source) {
            .rowid => rowid_place = place,
            .aggregate, .key => {}, // These are computed, not read.
            .column => |index| try stored.append(arena, .{
                // When the primary key of a `WITHOUT ROWID` table stores the same column twice, this is
                // the first one. Only a generated column can be missing, and such a table was refused.
                .position = std.mem.findScalar(usize, definition.?.record_columns, index).?,
                .place = place,
                .column = &definition.?.columns[index],
            }),
        };
        std.mem.sortUnstable(Stored, stored.items, {}, struct {
            fn isBefore(_: void, a: Stored, b: Stored) bool {
                return a.position < b.position;
            }
        }.isBefore);
        return .{ .stored = stored.items, .rowid_place = rowid_place };
    }

    /// Reads the values from the current row of `cursor` to their places in `values`. They are valid
    /// until the cursor moves or `arena` is freed. Damage in a part of the row that is not needed is
    /// not noticed.
    fn read(self: *const Needs, arena: Allocator, cursor: *const Cursor, values: []record.Value) Cursor.Error!void {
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
};

/// Moves a cursor through the rows whose rowids are in some ranges, and reads no page for others than it needs to
/// find these.
const Walk = struct {
    /// Those that are not finished. The current one is the first, or the last if the table is read backward.
    ranges: []const Range,
    is_backward: bool,
    /// Whether the cursor is at a row of the current range.
    is_inside: bool = false,

    const Range = rowid_range.Range;

    /// Returns false when there are no more rows.
    fn next(self: *Walk, cursor: *Cursor) Cursor.Error!bool {
        while (self.ranges.len > 0) {
            const range = self.ranges[if (self.is_backward) self.ranges.len - 1 else 0];
            const found = if (self.is_inside) try self.step(cursor, range) else try self.enter(cursor, range);
            self.is_inside = found and range.contains(cursor.rowid().?);
            if (self.is_inside) return true;
            self.ranges = if (self.is_backward) self.ranges[0 .. self.ranges.len - 1] else self.ranges[1..];
        }
        return false;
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
