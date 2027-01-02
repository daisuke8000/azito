//! The statements of the SQL benchmark, and the order in which they are compared and measured.
//! Uses neither libsqlite3 nor azito.

const std = @import("std");
const measurement = @import("measurement.zig");
const conditions = measurement.conditions;
const Engine = measurement.Engine;
const Result = measurement.Result;
const testing = std.testing;

/// A statement on the tables of the file to measure. Both engines run the same text.
pub const Query = enum {
    /// Read every column of every row.
    all,
    /// Read the rows that a condition keeps, which are about a tenth.
    filter,
    /// Make one row from all rows.
    aggregate,
    /// Make one row from each of 199 groups.
    group,
    /// Look up one row by a random rowid.
    lookup,
    /// Look up one row by a random value of a column with an index.
    index_lookup,
    /// Read half of the rows by a range of a column with an index, which does not have every column that is needed. SQLite finds
    /// them with the index. For azito these are too many, so it reads the whole table. `checkRange` tells when that is so.
    index_range,
    /// Join two tables on a column with an index, which does not have every column that is needed.
    index_join,
    /// Join two tables on a column without an index.
    plain_join,

    pub fn sql(self: Query) []const u8 {
        return switch (self) {
            .all => "SELECT * FROM t",
            .filter => "SELECT * FROM t WHERE r < 0.1",
            // No `avg` and no `sum` of real numbers, because versions of SQLite round them differently.
            .aggregate => "SELECT count(*), sum(n), min(r), max(r) FROM t",
            // Without the `ORDER BY`, no order of the groups is promised.
            .group => "SELECT n % 100, count(*), sum(n) FROM t GROUP BY n % 100 ORDER BY n % 100",
            .lookup => "SELECT * FROM t WHERE id = ?1",
            .index_lookup => "SELECT * FROM u WHERE a = ?1",
            // One row for all, because the engines read the rows in different orders.
            .index_range => std.fmt.comptimePrint("SELECT count(*), sum(b) FROM u WHERE a <= {d}", .{conditions.indexed_row_count / 2}),
            // Without the product, a row that is joined with the wrong one would not change the answer.
            .index_join => "SELECT count(*), sum(x.id * y.c) FROM u x JOIN u y ON y.a = x.b",
            .plain_join => "SELECT count(*), sum(x.id * y.id) FROM u x JOIN u y ON y.c = x.b",
        };
    }

    /// For a query that looks up one row by `?1`, the highest value to look up. Each one from 1 on has exactly one row.
    /// null for a query without a variable.
    pub fn highestKey(self: Query) ?i64 {
        return switch (self) {
            .lookup => conditions.row_count,
            .index_lookup => conditions.indexed_row_count,
            .all, .filter, .aggregate, .group, .index_range, .index_join, .plain_join => null,
        };
    }

    pub fn repeatCount(self: Query) usize {
        return switch (self) {
            .all, .filter, .aggregate, .group, .index_range, .index_join, .plain_join => conditions.scan_count,
            .lookup, .index_lookup => conditions.lookup_count,
        };
    }

    /// How many rows of the table one repeat reads, or how many it joins. The answer can have fewer.
    pub fn rowsPerRepeat(self: Query) u64 {
        return switch (self) {
            .all, .filter, .aggregate, .group => conditions.row_count,
            .index_range => conditions.indexed_row_count / 2,
            .index_join, .plain_join => conditions.indexed_row_count,
            .lookup, .index_lookup => 1,
        };
    }
};

/// What an engine answers to a query, without any times. The child process passes it to the parent as JSON.
pub const Answer = struct {
    /// The number of rows in the answer. For a lookup, those of all lookups together.
    rows: u64,
    /// `Digest.state` after every value of the answer.
    digest: u64,
};

/// Checks that `Query.index_range` finds more rows than the file has pages. That is when azito does not use the index, as the report says.
pub fn checkRange(file_bytes: u64) error{RangeTooSmall}!void {
    // azito uses an index for up to 4096 rows even if the file has fewer pages.
    const pages = @max(file_bytes / conditions.page_size, 4096);
    if (Query.index_range.rowsPerRepeat() <= pages) return error.RangeTooSmall;
}

pub const Pair = std.enums.EnumArray(Engine, Result);
pub const Results = std.enums.EnumArray(Query, Pair);

/// Measures every query with both engines. Before the first one is measured, the answers to all of them are compared,
/// and if any differ, or if a lookup did not find its row, this fails without measuring.
///
/// `runner` has the functions `answer(Engine, Query) !Answer`, `measure(Engine, Query) !Result`, and
/// `explain(Query, azito: Answer, sqlite: Answer) void`, which tells the user what differs.
pub fn measureAll(runner: anytype) !Results {
    for (std.enums.values(Query)) |query| {
        const a: Answer = try runner.answer(.azito, query);
        const b: Answer = try runner.answer(.sqlite, query);
        if (!std.meta.eql(a, b)) {
            runner.explain(query, a, b);
            return error.DifferentAnswers;
        }
        // Two engines that find nothing agree too, but then there is nothing to measure.
        if (query.highestKey() != null and a.rows != query.repeatCount()) return error.MissingRow;
    }
    var results: Results = undefined;
    for (std.enums.values(Query)) |query| {
        var pair: Pair = undefined;
        for (std.enums.values(Engine)) |engine| pair.set(engine, try runner.measure(engine, query));
        // The times are worth nothing if an engine answered something else while it was measured.
        if (pair.get(.azito).digest != pair.get(.sqlite).digest) return error.DifferentAnswers;
        results.set(query, pair);
    }
    return results;
}

/// Stands in for the engines. SQLite answers `wrong` differently from azito, by `rows` and `digest`.
const FakeRunner = struct {
    wrong: ?Query = null,
    rows: u64 = 0,
    digest: u64 = 0,
    /// Whether the difference is there only while measuring.
    only_measured: bool = false,
    /// A lookup of which neither engine finds one of the rows.
    missing: ?Query = null,
    answered: usize = 0,
    measured: usize = 0,
    explained: ?Query = null,

    fn answer(self: *FakeRunner, engine: Engine, query: Query) !Answer {
        // The answers must not be compared one query at a time between the measurements.
        try testing.expectEqual(0, self.measured);
        self.answered += 1;
        const differs = engine == .sqlite and self.wrong == query and !self.only_measured;
        return .{
            .rows = query.repeatCount() - @intFromBool(self.missing == query) + if (differs) self.rows else 0,
            .digest = @as(u64, 20) + @backingInt(query) + if (differs) self.digest else 0,
        };
    }

    fn measure(self: *FakeRunner, engine: Engine, query: Query) !Result {
        self.measured += 1;
        const differs = engine == .sqlite and self.wrong == query;
        return .{
            .rows = query.repeatCount() * query.rowsPerRepeat(),
            .digest = if (differs) self.digest else 0,
            .total_ns = 1,
            .p50_ns = self.measured,
            .p99_ns = 0,
            .start_bytes = 0,
            .peak_bytes = 0,
        };
    }

    fn explain(self: *FakeRunner, query: Query, a: Answer, b: Answer) void {
        std.debug.assert(!std.meta.eql(a, b));
        self.explained = query;
    }
};

test "bench: every query is measured with both engines after all answers were the same" {
    var runner: FakeRunner = .{};
    const results = try measureAll(&runner);
    const query_count = std.enums.values(Query).len;
    try testing.expectEqual(9, query_count);
    try testing.expectEqual(2 * query_count, runner.answered);
    try testing.expectEqual(2 * query_count, runner.measured);
    try testing.expectEqual(null, runner.explained);
    try testing.expectEqual(1, results.get(.all).get(.azito).p50_ns);
    try testing.expectEqual(18, results.get(.plain_join).get(.sqlite).p50_ns);
}

test "bench: a file with as many pages as the range has rows is refused" {
    const rows = Query.index_range.rowsPerRepeat();
    try checkRange(0);
    try checkRange((rows - 1) * conditions.page_size);
    try testing.expectError(error.RangeTooSmall, checkRange(rows * conditions.page_size));
}

test "bench: nothing is measured if any answer differs" {
    for (std.enums.values(Query)) |wrong| {
        for ([_]FakeRunner{
            .{ .wrong = wrong, .rows = 1 },
            .{ .wrong = wrong, .digest = 1 },
        }) |case| {
            var runner = case;
            try testing.expectError(error.DifferentAnswers, measureAll(&runner));
            try testing.expectEqual(0, runner.measured);
            try testing.expectEqual(wrong, runner.explained);
        }
    }
}

test "bench: an answer that differs only while measuring fails too" {
    for (std.enums.values(Query)) |wrong| {
        var runner: FakeRunner = .{ .wrong = wrong, .digest = 1, .only_measured = true };
        try testing.expectError(error.DifferentAnswers, measureAll(&runner));
    }
}

test "bench: nothing is measured if both engines miss a row that is looked up" {
    for ([_]Query{ .lookup, .index_lookup }) |missing| {
        var runner: FakeRunner = .{ .missing = missing };
        try testing.expectError(error.MissingRow, measureAll(&runner));
        try testing.expectEqual(0, runner.measured);
    }
}
