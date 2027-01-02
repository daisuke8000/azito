//! Tests that compare the rows and refusals of `azito.Database.query` with those of the real sqlite3.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;
const azito = @import("azito");
const evaluate_tests = @import("evaluate_tests.zig");
const fixtures_tests = @import("fixtures_tests.zig");
const forEach = evaluate_tests.forEach;
const Generator = evaluate_tests.Generator;
const Opened = @import("database_tests.zig").Opened;
const open_row = @import("open_row.zig");
const oracle = @import("sqlite3.zig");
const query_gen = @import("query_gen.zig");
const schema_tests = @import("schema_tests.zig");
const seeds = @import("seeds.zig");
const statements = @import("statements.zig");
const Value = azito.database.Value;
const writeValue = @import("compare_tests.zig").writeValue;
const Workspace = @import("workspace.zig").Workspace;

pub const Error = azito.Database.QueryError || azito.query.Rows.Error;

/// What azito finds for one statement.
pub const Outcome = struct {
    /// null if the statement did not start.
    column_count: ?usize = null,
    rows: []const []const statements.Value = &.{},
    /// Why there are no more rows, if that is not the end.
    refusal: ?Error = null,
};

/// What azito answers to `sql`.
pub fn answer(arena: Allocator, db: *azito.Database, sql: []const u8) !Outcome {
    return collect(arena, db.query(sql));
}

/// Reads all rows of a statement that was started.
pub fn collect(arena: Allocator, started: Error!azito.query.Rows) !Outcome {
    var rows = started catch |err| return .{ .refusal = err };
    defer rows.deinit();
    var found: std.ArrayList([]const statements.Value) = .empty;
    const refusal: ?Error = while (rows.next()) |maybe_row| {
        const row = maybe_row orelse break null;
        const copy = try arena.alloc(statements.Value, row.len);
        for (copy, row) |*to, from| to.* = switch (from) {
            .null => .null,
            .integer => |integer| .{ .integer = integer },
            .real => |real| .{ .real = @bitCast(real) },
            .text => |text| .{ .text = try text.toUtf8(arena) },
            .blob => |bytes| .{ .blob = try arena.dupe(u8, bytes) },
        };
        try found.append(arena, copy);
    } else |err| err;
    return .{ .column_count = rows.columnCount(), .rows = found.items, .refusal = refusal };
}

/// What sqlite3 says where azito gives `err`. Empty if sqlite3 does not refuse it.
fn reasonOf(err: Error) ![]const u8 {
    return switch (err) {
        error.UnknownTable => "no such table: ",
        error.MissingTable => "no tables specified",
        error.UnknownIndex => "no such index: ",
        error.UnknownColumn => "no such column: ",
        // The second word is another one for a name after `USING`.
        error.AmbiguousColumn => "ambiguous ",
        error.UnknownJoinColumn => "cannot join using column ",
        error.TableNotJoinedYet => "ON clause references tables to its right",
        error.TooManyTables => "at most 64 tables in a join",
        error.Syntax => "syntax error",
        error.Unreadable => "unrecognized token",
        error.VariableOutOfRange => "variable number must be between ?1 and ?",
        // For some of them, sqlite3 names the function and not the alias.
        error.MisusedAlias => "misuse of a",
        error.DatatypeMismatch => "datatype mismatch",
        error.MisusedHaving => "HAVING clause on a non-aggregate query",
        error.OutOfRange => " BY term out of range - should be between 1 and ",
        error.TooManyColumns => "too many ",
        error.TooManySelects => "too many terms in compound SELECT",
        error.ColumnCountMismatch => " do not have the same number of result columns",
        error.UnmatchedOrderTerm => "ORDER BY term does not match any column in the result set",
        error.Unsupported => "",
        else => evaluate_tests.reasonOf(switch (err) {
            inline error.UnknownFunction,
            error.WrongArgumentCount,
            error.HexTooBig,
            error.UnknownCollation,
            error.MisusedAggregate,
            error.TooManyAggregates,
            error.IntegerOverflow,
            error.InvalidEscape,
            error.PatternTooLong,
            error.TooBig,
            => |known| known,
            else => return err,
        }),
    };
}

pub fn expectReason(err: Error, refusal: ?[]const u8) !void {
    const reason = try reasonOf(err);
    if (reason.len == 0) return testing.expectEqual(null, refusal);
    errdefer std.debug.print("azito: {t}\n", .{err});
    const found = refusal orelse return error.NotRefused;
    if (std.mem.find(u8, found, reason) != null) return;
    // sqlite3 has another message for an `ORDER BY` or `LIMIT` before the last of several `SELECT`s.
    if (err == error.Syntax and std.mem.find(u8, found, " clause should come after ") != null) return;
    // sqlite3 has another message for a `DISTINCT` in an aggregate function.
    if (err == error.WrongArgumentCount and std.mem.find(u8, found, "DISTINCT aggregates must have exactly one argument") != null) return;
    // sqlite3 has another message for these in a `GROUP BY`.
    const is_aggregate = err == error.MisusedAggregate or err == error.MisusedAlias;
    if (!is_aggregate or std.mem.find(u8, found, "aggregate functions are not allowed in the GROUP BY clause") == null) return error.RefusedForAnotherReason;
}

pub const Order = enum {
    /// The rows come in the same order.
    same,
    /// sqlite3 can use an index, so only the set of rows is the same.
    any,
};

/// Compares each of `sources` on `database`, which `db` has open. Returns how many rows there were.
///
/// sqlite3 puts the rows into a table, because in the SQL that `statements.zig` puts around a `SELECT`, it would compute
/// some constants earlier than in the statement alone.
pub fn compare(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, database: []const u8, db: *azito.Database, sources: []const []const u8, order: Order) !usize {
    var log: Io.Writer.Allocating = .init(arena);
    errdefer std.debug.print("{s}", .{log.written()});
    const outcomes = try arena.alloc(Outcome, sources.len);
    var list: std.ArrayList(statements.Statement) = .empty;
    for (sources, outcomes, 0..) |sql, *outcome, n| {
        outcome.* = try answer(arena, db, sql);
        const count = outcome.column_count orelse {
            // The number of columns is not known.
            try list.append(arena, .{ .sql = try std.fmt.allocPrint(arena, "CREATE TEMP TABLE answer{d} AS {s}", .{ n, sql }), .columns = 0 });
            continue;
        };
        var table: Io.Writer.Allocating = .init(arena);
        // Without a type, a column keeps every value as it is.
        for (0..count) |i| try table.writer.print("{s}c{d}", .{ if (i == 0) "" else ", ", i });
        try list.append(arena, .{ .sql = try std.fmt.allocPrint(arena, "CREATE TEMP TABLE answer{d}({s})", .{ n, table.written() }), .columns = 0 });
        try list.append(arena, .{ .sql = try std.fmt.allocPrint(arena, "INSERT INTO answer{d} {s}", .{ n, sql }), .columns = 0 });
        try list.append(arena, .{ .sql = try std.fmt.allocPrint(arena, "SELECT * FROM answer{d} ORDER BY rowid", .{n}), .columns = count });
    }
    var answers = try statements.run(arena, space, sqlite3, database, list.items, &log.writer);
    var count: usize = 0;
    for (sources, outcomes) |sql, outcome| {
        const has_started = outcome.column_count != null;
        const refusal = answers[@intFromBool(has_started)].refusal;
        const rows = if (has_started) answers[2].rows else &.{};
        answers = answers[if (has_started) 3 else 1..];
        errdefer std.debug.print("sql: {s}\nsqlite3: {any} {?s}\nazito: {any}\n", .{ sql, rows, refusal, outcome });
        if (outcome.refusal) |err| {
            try expectReason(err, refusal);
            continue;
        }
        try testing.expectEqual(null, refusal);
        if (order == .any) {
            try testing.expectEqualDeep(try sorted(arena, rows), try sorted(arena, outcome.rows));
        } else {
            try testing.expectEqualDeep(rows, outcome.rows);
        }
        count += rows.len;
    }
    return count;
}

/// The rows as text, in the order of the text.
pub fn sorted(arena: Allocator, rows: []const []const statements.Value) ![][]const u8 {
    const lines = try formatRows(arena, rows);
    std.mem.sortUnstable([]const u8, lines, {}, struct {
        fn isBefore(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.isBefore);
    return lines;
}

fn formatRows(arena: Allocator, rows: []const []const statements.Value) ![][]const u8 {
    const lines = try arena.alloc([]const u8, rows.len);
    for (lines, rows) |*line, row| line.* = try formatRow(arena, row);
    return lines;
}

/// Two rows have the same text only if they are the same. `{any}` would leave out the bytes of texts and blobs.
fn formatRow(arena: Allocator, row: []const statements.Value) ![]const u8 {
    var line: Io.Writer.Allocating = .init(arena);
    for (row, 0..) |value, i| {
        if (i > 0) try line.writer.writeAll(", ");
        switch (value) {
            .null => try line.writer.writeAll("NULL"),
            .integer => |integer| try line.writer.print("{d}", .{integer}),
            .real => |bits| try line.writer.print("{e} (real {X:0>16})", .{ @as(f64, @bitCast(bits)), bits }),
            .text => |bytes| try line.writer.print("\"{f}\"", .{std.zig.fmtString(bytes)}),
            .blob => |bytes| try line.writer.print("x'{X}'", .{bytes}),
        }
    }
    return line.written();
}

pub fn create(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, database: []const u8, sql: []const u8) !void {
    var log: Io.Writer.Allocating = .init(arena);
    errdefer std.debug.print("{s}\n", .{log.written()});
    try schema_tests.create(arena, space, sqlite3, database, sql, &log.writer);
}

pub const known_tables =
    \\CREATE TABLE t(id INTEGER PRIMARY KEY, r REAL, s TEXT COLLATE nocase, i INT, x);
    \\INSERT INTO t VALUES (1, 1, 'one', '1', '1'), (2, 2.5, 'TWO', 2.0, 2), (5, NULL, 'One', NULL, x'31'), (9, '3', 4, 'four', 1e300);
    \\ALTER TABLE t ADD COLUMN later REAL DEFAULT 7;
    \\CREATE TABLE k(v, a TEXT, b INT, PRIMARY KEY(b, a)) WITHOUT ROWID;
    \\INSERT INTO k VALUES (1, 'x', 2), ('two', 'y', 1), (NULL, 'z', 1);
    \\CREATE TABLE empty(a);
    \\CREATE TABLE smallest(id INTEGER PRIMARY KEY, a);
    \\INSERT INTO smallest VALUES (1, 1), (2, -9223372036854775808), (3, 3);
;

test "query: well-known differences have the answers of sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "known.db", known_tables);
            var opened: Opened = undefined;
            try opened.init(space, "known.db");
            defer opened.deinit();
            const answered = [_][]const u8{
                "SELECT r, typeof(r) FROM t",
                "SELECT r || '', r + 1, r = 1, -r FROM t",
                "SELECT t.*, * FROM t",
                "SELECT *, x.*, 1 AS id FROM t AS x WHERE id > 1",
                "SELECT later, typeof(later) FROM t",
                "SELECT rowid, OID, id, main.t._rowid_ FROM t WHERE rowid <> 2",
                "SELECT s FROM t WHERE s = 'ONE'",
                "SELECT i, typeof(i), x, typeof(x) FROM t WHERE x = 1 OR i = '2'",
                "SELECT upper(s) AS z, length(z || 1) FROM t WHERE z LIKE 'o%' AND id BETWEEN 2 AND 9",
                "SELECT CASE s WHEN 'two' THEN r ELSE id END FROM t NOT INDEXED WHERE NOT (r IS NULL)",
                "SELECT * FROM k",
                "SELECT a, v FROM k WHERE b = 1 AND v IS NULL",
                "SELECT * FROM empty",
                "SELECT 1 FROM t",
                "SELECT 1, 'a' || 2, x'00ff', NULL, 1.0, 9e999 - 9e999",
                "SELECT 1 AS n WHERE n",
                "SELECT 1 WHERE NULL",
                "SELECT true, 2 IS true WHERE 'a' < 'b'",
            };
            try testing.expect(try compare(arena, space, sqlite3, "known.db", opened.db, &answered, .same) > 30);
            const first = try answer(arena, opened.db, "SELECT r, typeof(r) FROM t WHERE id = 1");
            try testing.expectEqualDeep(&[_][]const statements.Value{&.{ .{ .real = @bitCast(@as(f64, 1)) }, .{ .text = "real" } }}, first.rows);
        }
    }.run);
}

test "query: what sqlite3 refuses is refused for the same reason" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions compute some parts at other times.
            if (is_old) return;
            try create(arena, space, sqlite3, "known.db", known_tables);
            var opened: Opened = undefined;
            try opened.init(space, "known.db");
            defer opened.deinit();
            const failing = "abs(-9223372036854775808)";
            const sources = [_][]const u8{
                "SELECT nope FROM t",                               "SELECT 1 FROM nope",                                       "SELECT *",                                                           "SELECT u.* FROM t",
                "SELECT rowid FROM k",                              "SELECT 1 FROM t WHERE nope = 1",                           "SELECT nope(1) FROM empty",                                          "SELECT abs() FROM empty",
                "SELECT 1 FROM t INDEXED BY nope",                  "SELECT 1 FROM empty WHERE a = 0 AND nope()",               "SELECT 0x10000000000000000 FROM empty",                              "SELECT 0x10000000000000000 WHERE 0",
                "SELECT 1 FROM empty WHERE a = 'a' COLLATE nope",   "SELECT 1 FROM t WHERE",                                    "SELECT 1 1",                                                         "SELECT 'a",
                "SELECT abs(a) FROM smallest",                      "SELECT id FROM smallest WHERE abs(a) > 0",                 "SELECT id, a LIKE 'a' ESCAPE 'ab' FROM smallest",                    "SELECT id FROM smallest WHERE a > 1 OR abs(a)",
                // Whether the rest is computed depends on where a column is.
                "SELECT 1 FROM empty WHERE " ++ failing,            "SELECT 1 FROM empty WHERE a = 1 AND " ++ failing,          "SELECT 1 FROM empty WHERE 0.0 AND " ++ failing,                      "SELECT 1 FROM empty WHERE " ++ failing ++ " AND 0.0",
                "SELECT 1 FROM empty WHERE (a OR 1) = " ++ failing, "SELECT 1 FROM t WHERE x = 9 AND (" ++ failing ++ " OR x)", "SELECT 1 FROM t WHERE (x = 9 AND " ++ failing ++ ") COLLATE nocase", "SELECT " ++ failing ++ " FROM empty",
                "SELECT " ++ failing ++ " FROM t WHERE x = 9",      "SELECT " ++ failing ++ " FROM t",                          "SELECT " ++ failing,                                                 "SELECT " ++ failing ++ " WHERE 0",
                "SELECT 1 WHERE 0 AND " ++ failing,                 "SELECT 1 WHERE NULL AND " ++ failing,                      "SELECT 1 WHERE " ++ failing ++ " AND NULL",
            };
            _ = try compare(arena, space, sqlite3, "known.db", opened.db, &sources, .same);
        }
    }.run);
}

test "query: the most columns, terms, and aggregate functions are those of sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions have no limit for the aggregate functions.
            if (is_old) return;
            try create(arena, space, sqlite3, "known.db", known_tables);
            var opened: Opened = undefined;
            try opened.init(space, "known.db");
            defer opened.deinit();
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}", .{log.written()});
            const max_columns = azito.resolve.max_columns;
            const max_aggregates = azito.evaluate.max_aggregates;
            // Each part is there as often as the number says, and each `#` is another number every time.
            const cases = [_]struct { usize, []const u8, []const u8, []const u8, bool }{
                .{ max_columns, "SELECT ", "#", "", true },
                .{ max_columns + 1, "SELECT ", "#", "", false },
                .{ max_columns / 5, "SELECT ", "smallest.*, 1, 2, 3", " FROM smallest", true },
                .{ max_columns / 5, "SELECT 1, ", "smallest.*, 1, 2, 3", " FROM smallest", false },
                .{ max_columns, "SELECT id FROM t ORDER BY ", "id + #", "", true },
                .{ max_columns + 1, "SELECT id FROM t ORDER BY ", "id + #", "", false },
                .{ max_columns + 1, "SELECT 1 ORDER BY ", "1", "", false },
                .{ max_columns, "SELECT 1 FROM t GROUP BY ", "id + #", "", true },
                .{ max_columns + 1, "SELECT 1 FROM t GROUP BY ", "id + #", "", false },
                .{ max_aggregates, "SELECT 1 IN (", "sum(#)", ") FROM t", true },
                .{ max_aggregates + 1, "SELECT 1 IN (", "sum(#)", ") FROM t", false },
                .{ max_aggregates + 1, "SELECT 1 FROM t GROUP BY id HAVING 1 IN (", "sum(#)", ")", false },
            };
            var sources: [cases.len][]const u8 = undefined;
            var list: [cases.len]statements.Statement = undefined;
            for (cases, &sources, &list, 0..) |case, *source, *statement, n| {
                const count, const head, const part, const tail, _ = case;
                var sql: Io.Writer.Allocating = .init(arena);
                try sql.writer.writeAll(head);
                for (0..count) |i| {
                    if (i > 0) try sql.writer.writeAll(", ");
                    for (part) |byte| if (byte == '#') try sql.writer.print("{d}", .{i}) else try sql.writer.writeByte(byte);
                }
                try sql.writer.writeAll(tail);
                source.* = sql.written();
                statement.* = .{ .sql = try std.fmt.allocPrint(arena, "CREATE TEMP TABLE answer{d} AS {s}", .{ n, source.* }), .columns = 0 };
            }
            const answers = try statements.run(arena, space, sqlite3, "known.db", &list, &log.writer);
            for (cases, sources, answers) |case, source, found| {
                errdefer std.debug.print("{d} times: {s}...\nsqlite3: {?s}\n", .{ case[0], source[0..@min(source.len, 40)], found.refusal });
                const outcome = try answer(arena, opened.db, source);
                try testing.expectEqual(case[4], outcome.refusal == null);
                if (outcome.refusal) |err| try expectReason(err, found.refusal) else try testing.expectEqual(null, found.refusal);
            }
        }
    }.run);
}

test "query: the rows before an error are those of sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "known.db", known_tables);
            var opened: Opened = undefined;
            try opened.init(space, "known.db");
            defer opened.deinit();
            for ([_]struct { []const u8, usize }{
                .{ "SELECT id, abs(a) FROM smallest", 1 },
                .{ "SELECT id FROM smallest WHERE a < 0 OR abs(a)", 3 },
                .{ "SELECT id FROM smallest WHERE abs(a)", 1 },
                .{ "SELECT id FROM smallest WHERE id <> 1 AND abs(a)", 0 },
            }) |case| {
                errdefer std.debug.print("sql: {s}\n", .{case[0]});
                var log: Io.Writer.Allocating = .init(arena);
                errdefer std.debug.print("{s}", .{log.written()});
                const outcome = try answer(arena, opened.db, case[0]);
                const expected = try statements.run(arena, space, sqlite3, "known.db", &.{.{ .sql = case[0], .columns = outcome.column_count.? }}, &log.writer);
                try testing.expectEqual(case[1], outcome.rows.len);
                try testing.expectEqualDeep(expected[0].rows, outcome.rows);
                try testing.expectEqual(expected[0].refusal == null, outcome.refusal == null);
            }
        }
    }.run);
}

test "query: statements that sqlite3 answers but azito does not are unsupported" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "known.db", known_tables ++
                \\CREATE INDEX t_s ON t(s);
                \\CREATE VIEW seen AS SELECT * FROM t;
                \\CREATE TABLE computed(a, b AS (a + 1));
            );
            var opened: Opened = undefined;
            try opened.init(space, "known.db");
            defer opened.deinit();
            const sources = [_][]const u8{
                "SELECT json_group_array(s) FROM t GROUP BY s", "SELECT count(*) FROM t HAVING json_group_array(s)", "SELECT json_group_array(s) FROM t",    "SELECT 1 ORDER BY string_agg(1, 2)",
                "SELECT 1 FROM t FULL JOIN computed ON 1",      "SELECT 1 FROM t, computed",                         "SELECT 1 FROM t RIGHT JOIN seen ON 1", "SELECT 1 FROM t NATURAL FULL JOIN computed",
                "SELECT (SELECT 1)",                            "SELECT 1 FROM (SELECT 2)",                          "SELECT 1 UNION VALUES (2)",            "SELECT 1 WHERE EXISTS (SELECT 1)",
                "SELECT 1 FROM seen",                           "SELECT a FROM computed",                            "SELECT 1 FROM sqlite_schema",          "SELECT 1 FROM t INDEXED BY t_s WHERE s = 'one'",
                "SELECT count(*) OVER () FROM t",               "SELECT count(DISTINCT s) FILTER (WHERE s) FROM t",  "SELECT a FROM computed GROUP BY a",    "SELECT count(s ORDER BY s) FROM t",
            };
            for (sources) |sql| {
                errdefer std.debug.print("sql: {s}\n", .{sql});
                try testing.expectError(error.Unsupported, opened.db.query(sql));
            }
            _ = try compare(arena, space, sqlite3, "known.db", opened.db, &sources, .same);
        }
    }.run);
}

test "query: a table in parentheses is answered, joins are unsupported, and mistakes in them are refused" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "joined.db",
                \\CREATE TABLE a(id INTEGER PRIMARY KEY, k, x TEXT COLLATE NOCASE);
                \\INSERT INTO a VALUES (1, 1, 'P'), (2, 2, 'q'), (3, NULL, 'r');
                \\CREATE TABLE b(id INTEGER PRIMARY KEY, k INT, y TEXT);
                \\INSERT INTO b VALUES (1, 1, 'p'), (2, 1, 'pp'), (3, 3, 'Q'), (4, NULL, 'n');
            );
            var opened: Opened = undefined;
            try opened.init(space, "joined.db");
            defer opened.deinit();
            const one_table = [_][]const u8{
                "SELECT * FROM a",          "SELECT x FROM (a) WHERE x = 'Q'", "SELECT c.y, id FROM ((b)) AS c",
                "SELECT c.* FROM (b AS c)", "SELECT d.y FROM (b AS c) d",      "SELECT k, count(*) FROM (b) GROUP BY k",
            };
            try testing.expectEqual(3 + 1 + 4 + 4 + 4 + 3, try compare(arena, space, sqlite3, "joined.db", opened.db, &one_table, .same));
            _ = try compare(arena, space, sqlite3, "joined.db", opened.db, &.{ "SELECT c.y FROM (b AS c) d", "SELECT 1 FROM (nope)", "SELECT 1 FROM (a, b" }, .same);

            const joins = [_][]const u8{
                "SELECT 1 FROM (a JOIN b USING (k)) AS c", "SELECT 1 FROM a JOIN (b JOIN a c ON c.id = b.k) ON a.id = b.id",
            };
            // sqlite3 answers all of these.
            for (joins) |sql| try testing.expectError(error.Unsupported, opened.db.query(sql));
            _ = try compare(arena, space, sqlite3, "joined.db", opened.db, &joins, .same);

            for ([_][]const u8{
                "SELECT 1 FROM a LEFT b",              "SELECT 1 FROM a OUTER JOIN b", "SELECT 1 FROM a INNER OUTER JOIN b",
                "SELECT 1 FROM a NATURAL JOIN b ON 1", "SELECT 1 FROM a, b WHERE",     "SELECT 1 FROM (a, b) ON 1",
            }) |sql| {
                errdefer std.debug.print("sql: {s}\n", .{sql});
                try testing.expectError(error.Syntax, opened.db.query(sql));
                const result = try sqlite3.run(space, "joined.db", &.{sql}, .{});
                defer result.deinit(space.gpa);
                try testing.expect(!result.term.success());
            }
        }
    }.run);
}

test "query: a mistake in the names of joined tables is refused for the reason of sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            try create(arena, space, sqlite3, "joined.db",
                \\CREATE TABLE a(id INTEGER PRIMARY KEY, k, x TEXT COLLATE NOCASE);
                \\CREATE TABLE b(id INTEGER PRIMARY KEY, k INT, y TEXT);
            );
            var opened: Opened = undefined;
            try opened.init(space, "joined.db");
            defer opened.deinit();
            const more: [64][]const u8 = @splat(", a");
            const too_many = try std.mem.concat(arena, u8, &.{ "SELECT 1 FROM b", try std.mem.concat(arena, u8, &more) });
            for ([_]struct { anyerror, []const u8 }{
                .{ error.AmbiguousColumn, "SELECT id FROM a, b" },                                 .{ error.AmbiguousColumn, "SELECT * FROM a, a" },
                .{ error.AmbiguousColumn, "SELECT a.id FROM a, a" },                               .{ error.UnknownColumn, "SELECT z.id FROM a, b" },
                .{ error.UnknownTable, "SELECT z.* FROM a, b" },                                   .{ error.UnknownJoinColumn, "SELECT 1 FROM a JOIN b USING (x)" },
                .{ error.TableNotJoinedYet, "SELECT 1 FROM a LEFT JOIN b ON c.k = b.k JOIN a c" }, .{ error.TooManyTables, too_many },
                // Older versions take the rowid of one of them.
                .{ error.AmbiguousColumn, "SELECT rowid FROM a, b" },
            }, 0..) |case, i| {
                const expected, const sql = case;
                errdefer std.debug.print("sql: {s}\n", .{sql});
                try testing.expectError(expected, opened.db.query(sql));
                if (i < 8 or !is_old) _ = try compare(arena, space, sqlite3, "joined.db", opened.db, &.{sql}, .same);
            }
            // Without a mistake, they are answered.
            for ([_][]const u8{ "SELECT * FROM a p RIGHT JOIN a q", "SELECT k FROM a FULL JOIN b USING (k)", "SELECT 1 FROM a NATURAL RIGHT JOIN b JOIN a c ON c.k = b.k" }) |sql| {
                const outcome = try answer(arena, opened.db, sql);
                try testing.expectEqual(null, outcome.refusal);
                try testing.expectEqual(0, outcome.rows.len);
            }
        }
    }.run);
}

const joined_tables =
    \\CREATE TABLE a(id INTEGER PRIMARY KEY, k, x TEXT COLLATE NOCASE);
    \\INSERT INTO a VALUES (1, 1, 'P'), (2, 2, 'q'), (3, NULL, 'r');
    \\CREATE TABLE b(id INTEGER PRIMARY KEY, k INT, y TEXT);
    \\INSERT INTO b VALUES (1, 1, 'p'), (2, 1, 'pp'), (3, 3, 'Q'), (4, NULL, 'n');
    \\CREATE TABLE w(v TEXT, n REAL, PRIMARY KEY(v)) WITHOUT ROWID;
    \\INSERT INTO w VALUES ('1', 1), ('2', 2.5), ('Q', NULL);
    \\CREATE TABLE empty(a);
    \\CREATE TABLE c(x, z);
    \\INSERT INTO c VALUES ('p', 1), ('Q', 2), ('s', 3);
;

test "query: joins have the answers of sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "joined.db", joined_tables);
            var opened: Opened = undefined;
            try opened.init(space, "joined.db");
            defer opened.deinit();
            // Where the left side of `=` decides the collation, and where NULL is equal to nothing, other rules would give another number of rows.
            for ([_]struct { usize, []const u8 }{
                .{ 12, "SELECT * FROM a, b" },
                .{ 12, "SELECT * FROM a JOIN b" },
                .{ 12, "SELECT b.*, a.x FROM a CROSS JOIN b" },
                .{ 2, "SELECT x, y FROM a JOIN b ON x = y" },
                .{ 0, "SELECT x, y FROM a JOIN b ON y = x" },
                .{ 0, "SELECT x, y FROM b, a WHERE y = x" },
                .{ 2, "SELECT x, y FROM b, a WHERE y = x COLLATE nocase" },
                .{ 0, "SELECT x, y FROM a JOIN b ON x COLLATE binary = y" },
                .{ 2, "SELECT x, y FROM a JOIN b ON x BETWEEN y AND y" },
                .{ 2, "SELECT a.id, b.id FROM a JOIN b ON a.k = b.k" },
                .{ 3, "SELECT a.id, b.id FROM a JOIN b ON a.k IS b.k" },
                .{ 0, "SELECT 1 FROM a JOIN b ON 0" },
                .{ 1, "SELECT count(*) FROM a JOIN b ON 0" },
                .{ 0, "SELECT 1 FROM a JOIN b ON NULL WHERE a.id" },
                .{ 12, "SELECT 1 FROM a JOIN b ON 1" },
                .{ 0, "SELECT * FROM a, empty" },
                .{ 1, "SELECT count(*), max(a), x FROM empty, a" },
                // With and without a type, and in a table without a rowid.
                .{ 0, "SELECT v, a.id FROM w JOIN a ON v = k" },
                .{ 0, "SELECT v, a.id FROM w JOIN a ON k = v" },
                .{ 1, "SELECT v, n FROM w, b WHERE v = y" },
                .{ 1, "SELECT n, a.k FROM a CROSS JOIN w ON n = a.k" },
                .{ 2, "SELECT x AS z, y FROM a JOIN b ON z = y" },
                .{ 1, "SELECT a.k = b.k AS same, y FROM a JOIN b ON same AND y LIKE '%p%' WHERE length(y) = 2" },
                // Three tables, one of them with itself, and a condition on a table that comes later.
                .{ 2, "SELECT a.id, b.id, c.id FROM a JOIN b ON a.k = b.k JOIN a c ON c.id = b.id" },
                .{ 6, "SELECT 1 FROM a JOIN b ON c.k = b.k JOIN a c" },
                .{ 4, "SELECT p.id, q.id, r.id FROM a p, a q, a r WHERE p.id < q.id AND q.id <= r.id" },
                .{ 1, "SELECT * FROM a, b, w WHERE a.id = b.id AND b.y = v AND a.id = 3" },
                // Conditions on the rowids of both.
                .{ 1, "SELECT x, y FROM a, b WHERE a.id = 2 AND b.id = 3" },
                .{ 4, "SELECT x, y FROM a, b WHERE a.id IN (1, 3, 9) AND b.rowid BETWEEN 2 AND 3" },
                .{ 3, "SELECT x, y FROM a, b WHERE a.id = b.id" },
                .{ 6, "SELECT x, y FROM a, b WHERE a.id = 1 OR b.id = 3" },
                // The groups, and what is counted in them.
                .{ 1, "SELECT count(*), count(a.k), sum(b.k), min(x), max(y) FROM a, b" },
                .{ 1, "SELECT a.k, count(*), group_concat(DISTINCT x) FROM a JOIN b ON a.k = b.k GROUP BY a.k" },
                .{ 3, "SELECT x, count(y) FROM a, b GROUP BY x" },
                .{ 3, "SELECT a.id, count(*) FROM a, b GROUP BY a.id" },
                .{ 2, "SELECT x, sum(b.id) AS s FROM a, b WHERE b.id > a.id GROUP BY x HAVING s > 5 AND x <> 'z'" },
                .{ 1, "SELECT max(a.id) FROM a, b WHERE a.k = b.k" },
                .{ 3, "SELECT DISTINCT b.k FROM a, b" },
                .{ 9, "SELECT DISTINCT b.k, a.k FROM a, b" },
            }) |case| {
                errdefer std.debug.print("sql: {s}\n", .{case[1]});
                try testing.expectEqual(case[0], try compare(arena, space, sqlite3, "joined.db", opened.db, &.{case[1]}, .any));
            }
            // These leave only one possible order.
            for ([_]struct { usize, []const u8 }{
                .{ 12, "SELECT a.id, b.id FROM a, b ORDER BY a.id, b.id" },
                .{ 12, "SELECT a.id, b.id FROM a, b ORDER BY a.id DESC, b.id" },
                .{ 12, "SELECT a.id, b.id FROM a, b ORDER BY b.id, a.id DESC" },
                .{ 5, "SELECT a.id, b.id FROM a, b ORDER BY a.id DESC, b.rowid DESC LIMIT 5 OFFSET 2" },
                .{ 12, "SELECT x AS y, b.y, a.id, b.id FROM a, b ORDER BY y, b.id" },
                .{ 12, "SELECT x AS y, b.y, a.id, b.id FROM a, b ORDER BY b.y, y COLLATE binary DESC" },
                .{ 3, "SELECT x, y FROM a, b WHERE a.k IS NOT NULL ORDER BY y COLLATE nocase DESC, x LIMIT 3" },
                .{ 2, "SELECT DISTINCT b.k, a.k FROM a, b ORDER BY b.k DESC, 2 DESC LIMIT 2 OFFSET 1" },
                .{ 2, "SELECT x, count(*) FROM a JOIN b ON a.id <= b.id GROUP BY x ORDER BY count(*) DESC LIMIT 2" },
                .{ 1, "SELECT group_concat(y, x) FROM a CROSS JOIN b NOT INDEXED WHERE +(a.id < 3)" },
                .{ 0, "SELECT x FROM a, b ORDER BY x LIMIT 0" },
            }) |case| {
                errdefer std.debug.print("sql: {s}\n", .{case[1]});
                try testing.expectEqual(case[0], try compare(arena, space, sqlite3, "joined.db", opened.db, &.{case[1]}, .same));
            }
        }
    }.run);
}

test "query: LEFT JOIN, USING, and NATURAL have the answers of sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "joined.db", joined_tables);
            var opened: Opened = undefined;
            try opened.init(space, "joined.db");
            defer opened.deinit();
            for ([_]struct { usize, []const u8 }{
                // An `ON` leaves out no row of the first table, and a `WHERE` does.
                .{ 4, "SELECT * FROM a LEFT JOIN b ON a.k = b.k" },
                .{ 3, "SELECT a.id, b.id, x, y FROM a LEFT JOIN b ON a.k=b.k AND a.id=2" },
                .{ 3, "SELECT * FROM a LEFT JOIN b ON 0" },
                .{ 12, "SELECT * FROM a LEFT JOIN b" },
                .{ 3, "SELECT * FROM a LEFT JOIN empty ON 1" },
                .{ 0, "SELECT * FROM empty LEFT JOIN a ON 1" },
                .{ 2, "SELECT a.id, b.id FROM a LEFT JOIN b ON a.k = b.k WHERE b.id IS NULL" },
                .{ 2, "SELECT a.id, b.id FROM a LEFT JOIN b ON a.k = b.k WHERE b.id NOTNULL" },
                .{ 1, "SELECT a.id, b.id FROM a LEFT JOIN b ON a.k = b.k WHERE a.id = 2" },
                .{ 1, "SELECT a.id, b.id FROM a LEFT JOIN b ON a.k = b.k WHERE b.id = 2" },
                .{ 3, "SELECT a.id, b.id FROM a LEFT JOIN b ON a.k = b.k WHERE b.id IS NOT 2" },
                .{ 2, "SELECT a.id, b.id FROM a LEFT JOIN b ON a.k = b.k WHERE b.y IS NULL AND a.id + coalesce(b.id, 5) > 6" },
                // The row that the `WHERE` leaves out matches, so there is no row of NULLs for it.
                .{ 2, "SELECT a.id, b.id FROM a LEFT JOIN b ON b.id = 1 WHERE b.id IS NULL OR a.id > 1" },
                .{ 0, "SELECT a.id, b.id FROM a LEFT JOIN b ON b.id = 1 WHERE b.id IS NULL" },
                .{ 3, "SELECT a.id, b.id FROM a LEFT JOIN b ON b.id = 9" },
                .{ 6, "SELECT a.id, b.id FROM a LEFT JOIN b ON b.id IN (2, 4, 7)" },
                .{ 4, "SELECT a.id, b.id FROM a LEFT JOIN b ON b.id > 2 AND a.id = 2" },
                .{ 4, "SELECT x, y FROM a LEFT JOIN b ON x = y OR y LIKE 'p' || x" },
                // The rowid, the columns, and what is made of them in a row of NULLs.
                .{ 2, "SELECT b.rowid, b.*, typeof(b.id), b.id IS NULL, coalesce(y, x) FROM a LEFT JOIN b ON a.k = b.k WHERE b.rowid IS NULL" },
                .{ 2, "SELECT v, n, typeof(n), n IS NULL FROM a LEFT JOIN w ON v = x WHERE a.id < 3" },
                .{ 1, "SELECT count(b.id), count(*), count(y), sum(b.k), max(b.id), group_concat(y) FROM a LEFT JOIN b ON 0" },
                .{ 1, "SELECT count(b.id), count(*), max(b.id), x FROM a LEFT JOIN b ON a.k = b.k" },
                .{ 3, "SELECT x, count(y), count(*) FROM a LEFT JOIN b ON a.k = b.k GROUP BY x" },
                .{ 3, "SELECT b.id, count(*), a.id FROM a LEFT JOIN b ON a.k = b.k GROUP BY b.id" },
                .{ 1, "SELECT b.id, count(*) FROM a LEFT JOIN b ON a.k = b.k GROUP BY b.id HAVING b.id IS NULL" },
                .{ 1, "SELECT b.id, count(*) FROM a LEFT JOIN b ON a.k = b.k GROUP BY b.id HAVING b.id = 2" },
                .{ 2, "SELECT DISTINCT b.k FROM a LEFT JOIN b ON a.k = b.k" },
                // More tables. A later join sees the NULLs of an earlier one.
                .{ 4, "SELECT a.id, b.id, c.id FROM a LEFT JOIN b ON a.k = b.k LEFT JOIN a c ON c.id = b.id" },
                .{ 2, "SELECT a.id, b.id, c.id FROM a LEFT JOIN b ON a.k = b.k JOIN a c ON c.id = b.id" },
                .{ 4, "SELECT a.id, b.id, c.id FROM a LEFT JOIN b ON a.k = b.k JOIN a c ON c.id IS coalesce(b.id, 3)" },
                .{ 6, "SELECT a.id, b.id, c.id FROM a LEFT JOIN b ON a.k = b.k LEFT JOIN b c ON c.k IS b.k AND c.id < 4 WHERE a.id < 3 OR c.id IS NULL" },
                .{ 9, "SELECT a.id, e.a, b.id FROM a LEFT JOIN empty e LEFT JOIN b ON e.a IS NULL AND b.id < 4" },
                .{ 6, "SELECT 1 FROM a JOIN b ON c.k = b.k LEFT JOIN w ON v = a.k JOIN a c" },
                // A name of the result that is the whole `ON` counts as part of the `WHERE`.
                .{ 2, "SELECT a.k = b.k AS n, a.id, b.id FROM a LEFT JOIN b ON n" },
                .{ 4, "SELECT a.k = b.k AS n, a.id, b.id FROM a LEFT JOIN b ON +n" },
                .{ 0, "SELECT 0 AS n, a.id FROM a LEFT JOIN b ON n" },
                // The columns of a `USING` are there only once in a `*`, in the place of the first table.
                .{ 2, "SELECT * FROM a JOIN b USING(k)" },
                .{ 2, "SELECT a.*, b.* FROM a JOIN b USING(k)" },
                .{ 2, "SELECT b.*, *, k FROM a CROSS JOIN b USING (K)" },
                .{ 4, "SELECT *, k, a.k, b.k FROM a LEFT JOIN b USING(k)" },
                .{ 1, "SELECT * FROM a, b USING (k, id)" },
                .{ 1, "SELECT * FROM a JOIN b USING(k) WHERE k = 1 AND y = 'p'" },
                .{ 4, "SELECT *, k FROM a JOIN b USING (k) JOIN b c USING (k)" },
                .{ 4, "SELECT *, k FROM a LEFT JOIN b USING (k) LEFT JOIN a c USING (k, x)" },
                .{ 2, "SELECT k, count(*), count(b.k) FROM a LEFT JOIN b USING (k) GROUP BY k HAVING k IS NULL OR k = 2" },
                // `NATURAL` compares `id` and `k`.
                .{ 1, "SELECT * FROM a NATURAL JOIN b" },
                .{ 1, "SELECT a.*, b.* FROM a NATURAL INNER JOIN b" },
                .{ 1, "SELECT id, k, x, y FROM a NATURAL CROSS JOIN b" },
                .{ 3, "SELECT *, b.id, b.k FROM a NATURAL LEFT JOIN b" },
                .{ 3, "SELECT * FROM a NATURAL LEFT OUTER JOIN b NATURAL LEFT JOIN a c" },
                // Without a column with the same name, every row matches.
                .{ 9, "SELECT * FROM a NATURAL JOIN w" },
                .{ 9, "SELECT * FROM a NATURAL LEFT JOIN w" },
                // The collation and the affinity are those of the first table.
                .{ 2, "SELECT y, v FROM b p LEFT JOIN w ON y = v WHERE p.id > 2" },
                .{ 2, "SELECT * FROM a CROSS JOIN c USING (x)" },
                .{ 0, "SELECT * FROM c CROSS JOIN a USING (x)" },
                .{ 3, "SELECT * FROM c LEFT JOIN a USING (x)" },
            }) |case| {
                errdefer std.debug.print("sql: {s}\n", .{case[1]});
                try testing.expectEqual(case[0], try compare(arena, space, sqlite3, "joined.db", opened.db, &.{case[1]}, .any));
            }
            // These leave only one possible order.
            for ([_]struct { usize, []const u8 }{
                .{ 4, "SELECT a.id, b.id FROM a LEFT JOIN b ON a.k = b.k ORDER BY a.id, b.id" },
                .{ 4, "SELECT a.id, b.id FROM a LEFT JOIN b ON a.k = b.k ORDER BY a.id DESC, b.id DESC" },
                .{ 4, "SELECT a.id, b.id FROM a LEFT JOIN b ON a.k = b.k ORDER BY b.id, a.id" },
                .{ 2, "SELECT a.id, b.id FROM a LEFT JOIN b ON a.k = b.k ORDER BY b.id DESC NULLS FIRST, a.id LIMIT 2 OFFSET 1" },
                .{ 2, "SELECT a.id, b.rowid FROM a LEFT JOIN b USING (k) ORDER BY a.id, b.rowid LIMIT 1, 2" },
                .{ 3, "SELECT a.id, e.a, b.id FROM a LEFT JOIN empty e LEFT JOIN b ON b.id = a.id ORDER BY a.id DESC, e.rowid, b.id" },
                .{ 2, "SELECT DISTINCT b.k FROM a LEFT JOIN b USING (k) ORDER BY k, 1" },
            }) |case| {
                errdefer std.debug.print("sql: {s}\n", .{case[1]});
                try testing.expectEqual(case[0], try compare(arena, space, sqlite3, "joined.db", opened.db, &.{case[1]}, .same));
            }
        }
    }.run);
}

test "query: a LEFT JOIN, USING, or NATURAL is refused only for what sqlite3 computes" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions compute some parts at other times.
            if (is_old) return;
            try create(arena, space, sqlite3, "joined.db", joined_tables);
            var opened: Opened = undefined;
            try opened.init(space, "joined.db");
            defer opened.deinit();
            const failing = "abs(-9223372036854775808)";
            // Most of these have a column of `b` in the result. Without one, sqlite3 leaves out a `LEFT JOIN` that finds at most one row.
            const huge = "0x10000000000000000";
            for ([_]struct { ?Error, []const []const u8 }{
                .{ error.UnknownJoinColumn, &.{ "SELECT * FROM a JOIN b USING(nope)", "SELECT * FROM a LEFT JOIN b USING(k, nope)", "SELECT * FROM a JOIN b USING (x)", "SELECT * FROM a JOIN b USING (y)", "SELECT 1 FROM a JOIN b USING (rowid)" } },
                .{ error.AmbiguousColumn, &.{ "SELECT id FROM a LEFT JOIN b USING (k)", "SELECT k FROM a LEFT JOIN b ON 1", "SELECT k FROM a JOIN b USING (k), b c", "SELECT rowid FROM a NATURAL JOIN b" } },
                .{ error.TableNotJoinedYet, &.{ "SELECT b.id FROM a LEFT JOIN b ON c.id JOIN a c", "SELECT b.id FROM a LEFT JOIN b ON c.id JOIN a c WHERE b.id = 1" } },
                .{ error.MisusedAggregate, &.{ "SELECT b.id FROM a LEFT JOIN b ON count(*)", "SELECT count(*) FROM a LEFT JOIN b ON sum(a.k) > 1" } },
                .{ error.UnknownCollation, &.{"SELECT b.id FROM a LEFT JOIN b ON x = y COLLATE nope"} },
                // In the `ON` of a `LEFT JOIN`, a side that decides alone does not make the other side disappear.
                .{ error.HexTooBig, &.{ "SELECT b.id FROM a LEFT JOIN b ON " ++ huge ++ " OR 1", "SELECT b.id FROM a LEFT JOIN b ON 1 OR " ++ huge, "SELECT b.id FROM a LEFT JOIN b ON (abs(" ++ huge ++ ") IN ()) = 0" } },
                .{ error.IntegerOverflow, &.{
                    "SELECT b.id FROM a LEFT JOIN b ON " ++ failing,                       "SELECT b.id FROM a LEFT JOIN b ON " ++ failing ++ " OR 1",                                          "SELECT b.id FROM a LEFT JOIN b ON " ++ failing ++ " AND 0",
                    "SELECT b.id FROM a LEFT JOIN b ON (" ++ failing ++ " IN ()) = 0",     "SELECT b.id FROM a LEFT JOIN b ON (0 AND " ++ failing ++ ") = 0",                                   "SELECT b.id FROM a LEFT JOIN b ON 1 IN (1, 2, " ++ failing ++ ")",
                    "SELECT b.id FROM a LEFT JOIN b ON b.id = (" ++ failing ++ " OR 1)",   "SELECT b.id FROM a LEFT JOIN b ON 1 WHERE " ++ failing,                                             "SELECT 1 FROM empty LEFT JOIN b ON 1 JOIN a ON " ++ failing,
                    "SELECT b.id FROM a LEFT JOIN b ON b.id = 1 AND b.id = " ++ failing,   "SELECT b.id FROM a LEFT JOIN b ON b.id IN (8, 9) AND b.id = " ++ failing,                           "SELECT b.id FROM a LEFT JOIN b ON b.id > 3 AND b.id < " ++ failing,
                    "SELECT b.id FROM a LEFT JOIN b ON b.id > " ++ failing,                "SELECT b.id FROM a LEFT JOIN b ON abs(-9223372036854775808 + 0 * b.id) AND a.id = 9",               "SELECT 1 FROM empty LEFT JOIN b ON " ++ failing ++ " WHERE b.id = 1",
                    "SELECT abs(-9223372036854775808 + 0 * a.id) FROM a LEFT JOIN b ON 0", "SELECT 1 FROM a LEFT JOIN empty e ON 1 WHERE e.a IS NULL AND abs(-9223372036854775808 + 0 * a.id)",
                } },
                // None of these is refused, because what would be is not computed.
                .{
                    null,
                    &.{
                        "SELECT empty.a FROM a LEFT JOIN empty ON " ++ failing,                                                "SELECT 1 FROM empty LEFT JOIN b ON " ++ failing,                                         "SELECT b.id FROM a LEFT JOIN b ON 0.0 AND " ++ failing,
                        "SELECT b.id FROM a LEFT JOIN b ON 1 OR " ++ failing,                                                  "SELECT b.id FROM a LEFT JOIN b ON " ++ failing ++ " IN ()",                              "SELECT b.id FROM a LEFT JOIN b ON " ++ huge ++ " AND 0",
                        "SELECT b.id FROM a LEFT JOIN b ON b.id = 9 AND b.id = " ++ failing,                                   "SELECT b.id FROM a LEFT JOIN b ON b.id IN (8, " ++ failing ++ ") AND b.id IS 9",         "SELECT b.id FROM a LEFT JOIN b ON b.id > 9 AND b.id < " ++ failing,
                        "SELECT " ++ failing ++ " OR 1 AS n FROM a LEFT JOIN b ON +n",                                         "SELECT " ++ failing ++ " OR 1 AS n FROM a LEFT JOIN b ON n COLLATE nocase AND b.id = 1", "SELECT abs(-9223372036854775808 + 0 * b.id) FROM a LEFT JOIN b ON 0",
                        // The `WHERE` leaves out the row of NULLs, so its conditions come first.
                        "SELECT b.id FROM a LEFT JOIN b ON b.id <> 2 AND abs(-9223372036854775808 + 0 * b.id) WHERE b.id = 2", "SELECT b.id FROM a LEFT JOIN b ON abs(-9223372036854775806 - b.id) WHERE b.id = 1",
                    },
                },
            }) |case| for (case[1]) |sql| {
                errdefer std.debug.print("sql: {s}\n", .{sql});
                try testing.expectEqual(case[0], (try answer(arena, opened.db, sql)).refusal);
                _ = try compare(arena, space, sqlite3, "joined.db", opened.db, &.{sql}, .any);
            };
            // As many tables as there can be.
            const names = try arena.alloc([]const u8, azito.resolve.max_tables - 1);
            for (names, 0..) |*name, i| name.* = try std.fmt.allocPrint(arena, " {s} JOIN a t{d}", .{ if (i % 2 == 0) "NATURAL LEFT" else "NATURAL", i });
            const most = try std.mem.concat(arena, u8, &.{ "SELECT * FROM a", try std.mem.concat(arena, u8, names) });
            _ = try compare(arena, space, sqlite3, "joined.db", opened.db, &.{most}, .any);
        }
    }.run);
}

test "query: a join on the rowid of a table has the answers of sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "joined.db", joined_tables);
            var opened: Opened = undefined;
            try opened.init(space, "joined.db");
            defer opened.deinit();
            // The rows with a `JOIN`, and with a `LEFT JOIN`.
            for ([_]struct { usize, usize, []const u8 }{
                .{ 2, 3, "a {J} b ON a.k = b.rowid" },
                .{ 2, 3, "a {J} b ON b.id = a.id + 2" },
                .{ 3, 3, "a {J} b ON b.id IS a.id" },
                .{ 2, 3, "a {J} b ON a.k IS b.id" },
                .{ 2, 3, "a {J} b ON b.id COLLATE nocase = a.k COLLATE binary" },
                // None of these texts is a number.
                .{ 0, 3, "a {J} b ON b.id = a.x" },
                .{ 0, 3, "a {J} b ON a.x = b.id" },
                .{ 0, 3, "a {J} b ON b.id IS a.x" },
                .{ 0, 3, "a {J} b ON b.id = a.x || a.id" },
                .{ 2, 3, "a {J} b ON b.id = a.k || ''" },
                .{ 2, 3, "a {J} b ON b.id = ' ' || a.k || '.0 '" },
                .{ 1, 3, "a {J} b ON b.id = a.k / 2.0" },
                .{ 0, 3, "a {J} b ON b.id = CAST(a.k AS BLOB)" },
                .{ 1, 3, "a {J} b ON b.id = a.k AND b.y = 'pp'" },
                .{ 1, 3, "a {J} b ON b.id = a.id AND a.k = 1" },
                .{ 1, 3, "a {J} b ON b.id = a.id AND b.id = a.id * a.id" },
                .{ 2, 3, "a {J} b ON b.id = a.id AND b.id > 1" },
                .{ 1, 3, "a {J} b ON b.id = 2 AND b.id = a.id" },
                .{ 1, 3, "a {J} b ON b.id = a.id AND b.id IS 2" },
                .{ 0, 3, "a {J} b ON b.id = 2.5 AND b.id = a.id" },
                .{ 1, 3, "a {J} b ON b.id = a.id AND b.id IN (3, 4, 9)" },
                .{ 2, 3, "a {J} b USING (id) WHERE a.id IS NOT 2" },
                // The side with the rowid has other values of its own table, so all rows are read.
                .{ 3, 4, "a {J} b ON b.id = a.id + b.k - 1" },
                .{ 5, 5, "a {J} b ON b.id = a.id OR b.id = a.id + 2" },
                // From a table without rowids, and to tables that are joined later. A row of NULLs has no rowid that matches.
                .{ 2, 3, "w {J} b ON b.id = v" },
                .{ 2, 3, "a {J} b ON b.id = a.k {J} a c ON c.id = b.k" },
                .{ 0, 3, "a {J} b ON b.id = a.x {J} a c ON c.id = b.id" },
                .{ 1, 3, "a {J} b ON b.id = a.id + 2 {J} a c ON c.id = b.id AND c.id = a.id + 2" },
                .{ 0, 3, "a {J} empty ON empty.rowid = a.id" },
            }) |case| for ([_]usize{ case[0], case[1] }, [_][]const u8{ "CROSS JOIN", "LEFT JOIN" }) |expected, join| {
                // The `WHERE` of this one leaves out a row of `a`.
                const is_filtered = std.mem.find(u8, case[2], "WHERE") != null;
                const sql = try std.fmt.allocPrint(arena, "SELECT * FROM {s}", .{try std.mem.replaceOwned(u8, arena, case[2], "{J}", join)});
                errdefer std.debug.print("sql: {s}\n", .{sql});
                try testing.expectEqual(if (is_filtered) 2 else expected, try compare(arena, space, sqlite3, "joined.db", opened.db, &.{sql}, .any));
            };
            for ([_]struct { usize, []const u8 }{
                .{ 2, "SELECT a.id, b.id, y FROM a, b WHERE a.k = b.id ORDER BY a.id DESC" },
                .{ 3, "SELECT a.id, b.id, y FROM a LEFT JOIN b ON b.id = a.id + 2 ORDER BY a.id DESC, b.id DESC" },
                .{ 1, "SELECT a.id, b.id FROM a LEFT JOIN b ON b.id = a.id + 2 ORDER BY b.id, a.id LIMIT 1 OFFSET 1" },
                .{ 1, "SELECT a.id, b.id FROM a LEFT JOIN b ON b.id = a.x WHERE b.id IS NULL ORDER BY a.id LIMIT 1" },
                .{ 1, "SELECT count(*), count(b.id), max(y) FROM a LEFT JOIN b ON b.id = a.k" },
                .{ 2, "SELECT y IS NULL AS n, count(*) FROM a LEFT JOIN b ON b.id = a.k GROUP BY n ORDER BY n" },
            }) |case| {
                errdefer std.debug.print("sql: {s}\n", .{case[1]});
                try testing.expectEqual(case[0], try compare(arena, space, sqlite3, "joined.db", opened.db, &.{case[1]}, .same));
            }

            // The rowids at both ends, those that a real number cannot hold, and what is and is not a number.
            try create(arena, space, sqlite3, "edges.db", rowid_tables ++
                \\CREATE TABLE wanted(v, t TEXT, r REAL, n INT);
                \\INSERT INTO wanted(v) VALUES (-9223372036854775808), (9223372036854775807), (-9223372036854775808.0), (9223372036854775807.0), (9007199254740992.0),
                \\  (9007199254740993), ('9007199254740993'), ('-9223372036854775808'), ('-9223372036854775808.0'), ('9223372036854775808'), (0.0), (-0.0), ('-0'), (-1.5),
                \\  (-9e999), (9e999), (''), ('0x0'), ('0x'), (' 0 '), ('-1e0'), (x''), (x'30'), ('1 0'), (NULL);
                \\UPDATE wanted SET t = v, r = v, n = v;
            );
            var edges: Opened = undefined;
            try edges.init(space, "edges.db");
            defer edges.deinit();
            var found: usize = 0;
            for ([_][]const u8{ "v", "t", "r", "n", "+v", "v || ''", "CAST(v AS TEXT)", "-v" }) |value| for ([_][]const u8{ "CROSS", "LEFT" }) |join| for ([_][]const u8{ "=", "IS" }) |operator| {
                const sql = try std.fmt.allocPrint(arena, "SELECT w.rowid, e.rowid, a FROM wanted w {s} JOIN edges e ON e.rowid {s} w.{s}", .{ join, operator, value });
                const qualified = if (std.mem.findAny(u8, value, "+(-") == null) sql else try std.mem.replaceOwned(u8, arena, sql, "w.", "");
                const names = if (qualified.ptr == sql.ptr) sql else try std.mem.replaceOwned(u8, arena, qualified, "SELECT rowid", "SELECT w.rowid");
                found += try compare(arena, space, sqlite3, "edges.db", edges.db, &.{names}, .any);
            };
            try testing.expect(found > 16 * 25);
        }
    }.run);
}

test "query: a join on the rowid of a table is refused only for what sqlite3 computes" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions compute some parts at other times.
            if (is_old) return;
            try create(arena, space, sqlite3, "joined.db", joined_tables ++ "\nCREATE TABLE none(id INTEGER PRIMARY KEY, k);");
            var opened: Opened = undefined;
            try opened.init(space, "joined.db");
            defer opened.deinit();
            const overflow = "abs(-9223372036854775808 + 0 * ";
            // `{F}` is refused for each row of `a`, `{S}` only for the second one, and `{T}` for each row of the table that is looked up.
            const conditions = [_][]const u8{
                "t.rowid = {F}", "{F} = t.rowid",            "t.rowid IS {F}", "t.rowid = {S}",                       "t.rowid = a.k", "a.k = t.rowid",              "t.rowid = a.id + 9",
                "t.rowid = a.x", "t.rowid = {F} + {T}",      "t.rowid = 2",    "t.rowid = 9",                         "t.rowid = 'x'", "t.rowid IS 9",               "2 IS t.rowid",
                "{T}",           "t.rowid = CAST(9 AS INT)", "t.rowid > {T}",  "t.rowid < abs(-9223372036854775808)", "a.id > 1",      "t.rowid COLLATE nocase = 9",
            };
            var list: std.ArrayList(statements.Statement) = .empty;
            for ([_][]const u8{ "CROSS", "LEFT" }) |join| for ([_][]const u8{ "b", "none" }) |table| {
                for (conditions, 0..) |first, i| for (conditions, 0..) |second, j| {
                    // What constants alone do is compared elsewhere.
                    const has_value = for ([_][]const u8{ first, second }) |one| {
                        if (std.mem.find(u8, one, "{F}") != null or std.mem.find(u8, one, "{S}") != null or std.mem.find(u8, one, "a.") != null) break true;
                    } else false;
                    if (!has_value) continue;
                    const on = if (i == j) first else try std.fmt.allocPrint(arena, "{s} AND {s}", .{ first, second });
                    var sql: []const u8 = try std.fmt.allocPrint(arena, "SELECT a.id, t.rowid FROM a {s} JOIN {s} t ON {s}", .{ join, table, on });
                    for ([_][2][]const u8{ .{ "{F}", overflow ++ "a.id)" }, .{ "{S}", "CASE a.id WHEN 2 THEN " ++ overflow ++ "a.id) ELSE a.id END" }, .{ "{T}", overflow ++ "t.k)" } }) |pair| {
                        sql = try std.mem.replaceOwned(u8, arena, sql, pair[0], pair[1]);
                    }
                    try list.append(arena, .{ .sql = sql, .columns = 2 });
                };
            };
            // sqlite3 knows that there are no rows if the third or a later table is empty, but not from a `LEFT JOIN` on.
            for ([_][]const u8{
                "a CROSS JOIN c CROSS JOIN b t ON t.rowid = {F}",     "a CROSS JOIN c CROSS JOIN empty t ON t.rowid = {F}",              "a CROSS JOIN c LEFT JOIN empty t ON t.rowid = {F}",
                "a CROSS JOIN b t ON t.rowid = {F} CROSS JOIN empty", "a CROSS JOIN b t ON t.rowid = {F} CROSS JOIN c CROSS JOIN empty", "a LEFT JOIN b t ON t.rowid = {F} CROSS JOIN empty",
                "a CROSS JOIN b t ON t.rowid = {F} LEFT JOIN empty",  "a CROSS JOIN empty t ON t.rowid = {F} CROSS JOIN c",              "a CROSS JOIN c CROSS JOIN empty t ON t.rowid = 1 AND t.rowid = {F}",
                "empty CROSS JOIN a CROSS JOIN b t ON t.rowid = {F}", "a CROSS JOIN b t ON t.rowid = {F} CROSS JOIN w",
            }) |from| {
                const sql = try std.mem.replaceOwned(u8, arena, from, "{F}", overflow ++ "a.id)");
                try list.append(arena, .{ .sql = try std.fmt.allocPrint(arena, "SELECT a.id, t.rowid FROM {s}", .{sql}), .columns = 2 });
            }
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}", .{log.written()});
            const answers = try statements.run(arena, space, sqlite3, "joined.db", list.items, &log.writer);
            var refused: usize = 0;
            var different: usize = 0;
            for (list.items, answers) |statement, expected| {
                const outcome = try answer(arena, opened.db, statement.sql);
                // The tables are read in the written order, so the rows before the one that is refused are the same too.
                const is_same = if (expectSameOrder(arena, expected.rows, expected.refusal, outcome)) true else |_| false;
                if (!is_same or expected.rows.len != outcome.rows.len) {
                    std.debug.print("sql: {s}\nsqlite3: {any} {?s}\nazito: {any}\n", .{ statement.sql, expected.rows, expected.refusal, outcome });
                    different += 1;
                }
                refused += @intFromBool(outcome.refusal != null);
            }
            try testing.expectEqual(0, different);
            // The comparison means little if all are refused, or none.
            try testing.expect(refused > 300);
            try testing.expect(list.items.len - refused > 300);
        }
    }.run);
}

test "query: a join on the rowid reads only as many pages as the rows of the first table need" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            for ([_]usize{ 1_000, 100_000 }) |row_count| {
                const database = try std.fmt.allocPrint(arena, "looked-up-{d}.db", .{row_count});
                // All rows of `a` and `few` are on one page each. The rowids in `k` are far from each other, and every fourth one is missing or no number.
                try create(arena, space, sqlite3, database, try std.fmt.allocPrint(arena,
                    \\PRAGMA page_size = 1024;
                    \\CREATE TABLE a(id INTEGER PRIMARY KEY, k);
                    \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 40)
                    \\  INSERT INTO a SELECT i, CASE WHEN i % 8 = 0 THEN 'x' WHEN i % 4 = 0 THEN -i ELSE i * ({d} / 40) END FROM n;
                    \\CREATE TABLE few(id INTEGER PRIMARY KEY, k);
                    \\INSERT INTO few SELECT id, k FROM a WHERE id < 4;
                    \\CREATE TABLE b(id INTEGER PRIMARY KEY, body);
                    \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < {d}) INSERT INTO b SELECT i, zeroblob(100) FROM n;
                , .{ row_count, row_count }));
                var opened: Opened = undefined;
                try opened.init(space, database);
                defer opened.deinit();
                const depth = depth: {
                    var cursor = try (try opened.db.table("b")).cursor();
                    defer cursor.deinit();
                    try testing.expect(try cursor.first());
                    break :depth cursor.tree.rows.path.depth;
                };
                for ([_]struct { usize, usize, []const u8 }{
                    // How many rows of `b` are looked for, and how many rows there are.
                    .{ 30, 30, "a CROSS JOIN b ON a.k = b.rowid" },
                    .{ 30, 40, "a LEFT JOIN b ON a.k = b.rowid" },
                    .{ 30, 30, "a CROSS JOIN b ON b.id IS a.k AND length(body) = 100 AND b.id > 0" },
                    .{ 40, 40, "a CROSS JOIN b ON b.id = a.id + 2" },
                    .{ 40, 40, "a LEFT JOIN b ON b.id = a.id + 2 ORDER BY a.id DESC, b.id DESC" },
                    .{ 3, 3, "few CROSS JOIN b ON b.id = few.k" },
                    .{ 3, 3, "few LEFT JOIN b ON few.k = b.id ORDER BY body, b.id" },
                    .{ 0, 0, "few CROSS JOIN b ON b.id = few.k || 'x'" },
                    .{ 0, 3, "few LEFT JOIN b ON b.id = few.k || 'x'" },
                    .{ 6, 3, "few LEFT JOIN b ON b.id = few.k LEFT JOIN b c ON c.id = b.id - 1" },
                    .{ 1, 1, "few CROSS JOIN b ON b.id = 1 AND b.id = few.id" },
                }) |case| {
                    const looked_up, const expected_rows, const from = case;
                    const sql = try std.fmt.allocPrint(arena, "SELECT b.id, length(b.body) FROM {s}", .{from});
                    errdefer std.debug.print("sql: {s}\n", .{sql});
                    var counted: azito.FaultStorage = .init(testing.allocator, .{ .n = std.math.maxInt(u64), .options = .{ .op = .read } });
                    const file = try counted.wrap(try opened.files.openReadOnly());
                    defer file.close();
                    const db: *azito.Database = try .open(testing.allocator, file, .{});
                    defer db.close();
                    const before = counted.count;
                    const outcome = try answer(arena, db, sql);
                    // One more for the header of the file.
                    const pages = counted.count - before - 1;
                    errdefer std.debug.print("{d} rows, depth {d}: {d} pages\n", .{ row_count, depth, pages });
                    try testing.expectEqual(null, outcome.refusal);
                    try testing.expectEqual(expected_rows, outcome.rows.len);
                    // The other table has one page. A rowid that is missing adds the pages on the way to its place, and those are the same for all here.
                    try testing.expect(pages <= 1 + depth * (looked_up + 1));
                    _ = try compare(arena, space, sqlite3, database, opened.db, &.{sql}, .any);
                }
            }
        }
    }.run);
}

test "query: RIGHT JOIN and FULL JOIN have the answers of sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions can have no `RIGHT JOIN`.
            if (is_old) return;
            try create(arena, space, sqlite3, "joined.db", joined_tables);
            var opened: Opened = undefined;
            try opened.init(space, "joined.db");
            defer opened.deinit();
            for ([_]struct { usize, []const u8 }{
                .{ 4, "SELECT * FROM a RIGHT JOIN b ON a.k = b.k" },
                .{ 6, "SELECT * FROM a FULL JOIN b ON a.k = b.k" },
                .{ 12, "SELECT * FROM a RIGHT OUTER JOIN b" },
                .{ 7, "SELECT * FROM a FULL JOIN b ON 0" },
                .{ 4, "SELECT * FROM a RIGHT JOIN b ON NULL" },
                .{ 12, "SELECT * FROM a FULL JOIN b ON 1" },
                .{ 0, "SELECT * FROM a RIGHT JOIN empty ON 1" },
                .{ 3, "SELECT * FROM empty RIGHT JOIN a ON 1" },
                .{ 3, "SELECT * FROM a FULL JOIN empty ON 1" },
                .{ 3, "SELECT * FROM empty FULL JOIN a" },
                .{ 6, "SELECT * FROM a FULL JOIN b USING(k)" },
                .{ 6, "SELECT k, a.k, b.k FROM a FULL JOIN b USING(k)" },
                .{ 2, "SELECT k, typeof(k), a.x, b.y FROM a FULL JOIN b USING (k) WHERE k = 3 OR k = 2" },
                .{ 4, "SELECT * FROM a RIGHT JOIN b USING (k)" },
                .{ 4, "SELECT k, a.k, * FROM a RIGHT JOIN b USING (k)" },
                .{ 4, "SELECT k FROM b RIGHT JOIN a USING (k)" },
                .{ 7, "SELECT * FROM a FULL JOIN b USING (k) FULL JOIN a c USING (k)" },
                .{ 6, "SELECT k FROM a RIGHT JOIN b USING (k) FULL JOIN a c USING (k)" },
                .{ 4, "SELECT k FROM a FULL JOIN b USING (k) RIGHT JOIN a c USING (k)" },
                .{ 3, "SELECT k, c.id FROM a FULL JOIN b USING (k) JOIN a c USING (k)" },
                .{ 6, "SELECT k, c.id FROM a FULL JOIN b USING (k) LEFT JOIN a c USING (k)" },
                .{ 6, "SELECT * FROM a NATURAL FULL JOIN b" },
                .{ 4, "SELECT * FROM a NATURAL RIGHT JOIN b" },
                .{ 7, "SELECT * FROM a NATURAL FULL JOIN b NATURAL FULL JOIN a c" },
                .{ 2, "SELECT a.id, a.k, a.x, b.id FROM a RIGHT JOIN b ON a.k = b.k WHERE a.id IS NULL" },
                .{ 2, "SELECT a.id, b.id FROM a RIGHT JOIN b ON a.k = b.k WHERE a.id = 1" },
                .{ 3, "SELECT a.id, b.id FROM a RIGHT JOIN b ON a.k = b.k WHERE b.id > 1" },
                .{ 2, "SELECT a.id, b.id FROM a FULL JOIN b ON a.k = b.k WHERE a.id > 1" },
                .{ 3, "SELECT a.id, b.id FROM a FULL JOIN b ON a.k = b.k WHERE b.id > 1" },
                .{ 2, "SELECT a.id, b.id FROM a FULL JOIN b ON a.k = b.k WHERE a.id AND b.id" },
                .{ 4, "SELECT a.id, b.id FROM a FULL JOIN b ON a.k = b.k WHERE a.id IS NULL OR b.id IS NULL" },
                .{ 3, "SELECT a.id, b.id FROM a FULL JOIN b ON a.k = b.k WHERE coalesce(a.id, b.id) > 2" },
                .{ 0, "SELECT a.id, b.id FROM a FULL JOIN b ON a.k = b.k WHERE 0" },
                .{ 4, "SELECT a.id, b.id FROM a RIGHT JOIN b ON a.k = b.k AND a.id = 2" },
                .{ 6, "SELECT a.id, b.id FROM a RIGHT JOIN b ON b.id = 1" },
                .{ 4, "SELECT a.id, b.id FROM a RIGHT JOIN b ON x = y" },
                .{ 3, "SELECT a.id, b.id FROM b RIGHT JOIN a ON x = y" },
                .{ 6, "SELECT a.rowid, a.id IS NULL, b.rowid, coalesce(x, y) FROM a FULL JOIN b ON a.k = b.k" },
                .{ 6, "SELECT v, n, x FROM w FULL JOIN a ON v = x" },
                .{ 6, "SELECT v, n, x FROM a FULL JOIN w ON v = x" },
                .{ 2, "SELECT a.k = b.k AS n, a.id, b.id FROM a FULL JOIN b ON n" },
                .{ 2, "SELECT a.id IS 1 AS n, a.id, b.id FROM a RIGHT JOIN b ON n AND a.k = b.k" },
                .{ 4, "SELECT a.id IS 1 AS n, a.id, b.id FROM a RIGHT JOIN b ON +n AND a.k = b.k" },
                .{ 3, "SELECT a.id, b.id, c.id FROM a RIGHT JOIN b ON a.k = b.k RIGHT JOIN a c ON c.id = b.id + 2" },
                .{ 3, "SELECT a.id, b.id, c.id FROM a RIGHT JOIN b ON a.k = b.k JOIN a c ON c.id = b.id" },
                .{ 2, "SELECT a.id, b.id, c.id FROM a RIGHT JOIN b ON a.k = b.k JOIN a c ON c.id IS a.id" },
                .{ 4, "SELECT a.id, b.id, c.id FROM a RIGHT JOIN b ON a.k = b.k LEFT JOIN a c ON c.id = b.id AND a.id IS NULL" },
                .{ 3, "SELECT a.id, b.id, c.id FROM a LEFT JOIN b ON a.k = b.k RIGHT JOIN a c ON c.id = b.id" },
                .{ 3, "SELECT a.id, b.id, c.id FROM a LEFT JOIN b ON a.k = b.k FULL JOIN a c ON c.id = b.id WHERE b.id IS NULL" },
                .{ 3, "SELECT a.id, b.id, c.id FROM a JOIN b ON a.k = b.k FULL JOIN a c ON c.id = b.id" },
                .{ 3, "SELECT a.id, b.id, c.id FROM a CROSS JOIN b ON a.k = b.k AND b.id > 1 RIGHT JOIN a c ON c.id = b.id OR c.id = 3" },
                .{ 6, "SELECT a.id, b.id, e.a FROM a FULL JOIN b ON a.k = b.k FULL JOIN empty e ON 1" },
                .{ 3, "SELECT a.id, b.id, c.id FROM a FULL JOIN empty e FULL JOIN b ON a.k = b.k RIGHT JOIN a c ON c.id = b.id WHERE e.a IS NULL" },
                .{ 2, "SELECT a.id, count(*) FROM a RIGHT JOIN b USING (k) GROUP BY a.id" },
                .{ 1, "SELECT a.id, count(*) FROM a RIGHT JOIN b USING (k) GROUP BY a.id HAVING a.id IS NULL" },
                .{ 4, "SELECT DISTINCT k FROM a FULL JOIN b USING (k)" },
                .{ 2, "SELECT DISTINCT a.k FROM a RIGHT JOIN b ON a.k = b.k" },
                .{ 3, "SELECT k FROM a FULL JOIN b USING (k) WHERE k IN (1, 2, 5)" },
                .{ 4, "SELECT x FROM a FULL JOIN c USING (x)" },
                .{ 2, "SELECT x FROM a FULL JOIN c USING (x) WHERE x = 'S' OR x = 'Q'" },
                .{ 1, "SELECT x FROM c FULL JOIN a USING (x) WHERE x = 'S' OR x = 'Q'" },
                .{ 4, "SELECT x, count(*) FROM a FULL JOIN c USING (x) GROUP BY x" },
                .{ 4, "SELECT x COLLATE binary, max(z) FROM a FULL JOIN c USING (x) GROUP BY x" },
                .{ 4, "SELECT x = 'q', x > 'Q', x LIKE 'q', x IN ('q'), x IN ('a', 'b', 'q'), x BETWEEN 'Q' AND 'q', CASE x WHEN 'q' THEN 1 END, max(x, 'Z') FROM a FULL JOIN c USING (x)" },
            }) |case| {
                errdefer std.debug.print("sql: {s}\n", .{case[1]});
                try testing.expectEqual(case[0], try compare(arena, space, sqlite3, "joined.db", opened.db, &.{case[1]}, .any));
            }
            // These leave only one possible order, or read the tables in the written one.
            for ([_]struct { usize, []const u8 }{
                .{ 6, "SELECT a.id, b.id FROM a FULL JOIN b ON a.k = b.k ORDER BY a.id, b.id" },
                .{ 6, "SELECT a.id, b.id FROM a FULL JOIN b ON a.k = b.k ORDER BY a.id DESC, b.id DESC" },
                .{ 4, "SELECT a.id, b.id FROM a RIGHT JOIN b ON a.k = b.k ORDER BY b.id DESC, a.id" },
                .{ 2, "SELECT a.id, b.id FROM a RIGHT JOIN b ON a.k = b.k ORDER BY a.id, b.id LIMIT 2 OFFSET 1" },
                .{ 6, "SELECT k, a.id, b.id FROM a FULL JOIN b USING (k) ORDER BY k NULLS LAST, a.id, b.id" },
                .{ 3, "SELECT DISTINCT k FROM a FULL JOIN b USING (k) ORDER BY k DESC LIMIT 3" },
                .{ 4, "SELECT x, a.id, c.z FROM a FULL JOIN c USING (x) ORDER BY x, c.z" },
                .{ 4, "SELECT k, count(*) FROM a FULL JOIN b USING (k) GROUP BY k ORDER BY k DESC" },
                .{ 6, "SELECT a.id, b.id FROM a NOT INDEXED FULL JOIN b NOT INDEXED ON +(a.k = b.k)" },
                .{ 3, "SELECT a.id, b.id, c.id FROM a RIGHT JOIN b NOT INDEXED ON +(a.k = b.k) RIGHT JOIN a c NOT INDEXED ON +(c.id = b.id + 2)" },
                .{ 3, "SELECT a.id, b.id FROM a NOT INDEXED FULL JOIN b NOT INDEXED ON +(a.k = b.k) LIMIT 3 OFFSET 2" },
                .{ 1, "SELECT group_concat(coalesce(x, '-') || coalesce(y, '-')), x FROM a NOT INDEXED FULL JOIN b NOT INDEXED ON +(a.k = b.k)" },
            }) |case| {
                errdefer std.debug.print("sql: {s}\n", .{case[1]});
                try testing.expectEqual(case[0], try compare(arena, space, sqlite3, "joined.db", opened.db, &.{case[1]}, .same));
            }
            // A shared column can have values of another type than that of the first table, and equal ones can look different.
            try create(arena, space, sqlite3, "mixed.db",
                \\CREATE TABLE p(i INTEGER PRIMARY KEY, k, s TEXT COLLATE nocase);
                \\INSERT INTO p VALUES (1, 1, 'a'), (2, 1.0, 'A'), (3, '1', 'b'), (4, 2, 'B');
                \\CREATE TABLE q(j INTEGER PRIMARY KEY, k, s TEXT);
                \\INSERT INTO q VALUES (1, 5.0, 'C'), (2, 5, 'c'), (3, 2, 'b'), (4, 7, 'C');
                \\CREATE TABLE words(k TEXT);
                \\INSERT INTO words VALUES ('x'), ('1');
                \\CREATE TABLE whole(k INT);
                \\INSERT INTO whole VALUES (1), (2), (3);
                \\CREATE TABLE reals(k REAL);
                \\INSERT INTO reals VALUES (4), (2);
            );
            var mixed: Opened = undefined;
            try mixed.init(space, "mixed.db");
            defer mixed.deinit();
            for ([_][]const u8{ "k", "+k", "x.k", "s", "s COLLATE binary" }) |column| for ([_][]const u8{ "max(x.i)", "min(y.j)", "max(y.j)", "count(*)" }) |call| {
                const shared: []const u8 = if (std.mem.startsWith(u8, column, "s")) "s" else "k";
                const sql = try std.fmt.allocPrint(arena, "SELECT {s}, {s} FROM p x NOT INDEXED FULL JOIN q y NOT INDEXED USING ({s}) GROUP BY {s}", .{ column, call, shared, shared });
                _ = try compare(arena, space, sqlite3, "mixed.db", mixed.db, &.{sql}, .same);
            };
            const tables = [_][]const u8{ "words", "whole", "reals" };
            for (tables) |left| for (tables) |right| for ([_][]const u8{ "IN (1, 2, 3)", "IN ('1', '2', 'x')", "NOT IN (1, 2, 3)", "IN (1, 2)", "IN (1, NULL, 2)", "= '1'", "BETWEEN 1 AND '3'" }) |condition| {
                const sql = try std.fmt.allocPrint(arena, "SELECT k, typeof(k), k {s} FROM {s} FULL JOIN {s} x USING (k)", .{ condition, left, right });
                _ = try compare(arena, space, sqlite3, "mixed.db", mixed.db, &.{sql}, .any);
            };
        }
    }.run);
}

test "query: a RIGHT JOIN or FULL JOIN is refused only for what sqlite3 computes" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions compute some parts at other times.
            if (is_old) return;
            try create(arena, space, sqlite3, "joined.db", joined_tables);
            var opened: Opened = undefined;
            try opened.init(space, "joined.db");
            defer opened.deinit();
            const failing = "abs(-9223372036854775808)";
            for ([_]struct { ?Error, []const []const u8 }{
                .{ error.IntegerOverflow, &.{
                    "SELECT b.id FROM a RIGHT JOIN b ON " ++ failing,
                    "SELECT b.id FROM a RIGHT JOIN b ON " ++ failing ++ " OR 1",
                    "SELECT b.id FROM a FULL JOIN b ON " ++ failing,
                    "SELECT 1 FROM a RIGHT JOIN empty ON 1 WHERE " ++ failing,
                    "SELECT b.id FROM empty e JOIN a ON " ++ failing ++ " RIGHT JOIN b ON 1 WHERE e.a = 1",
                    "SELECT b.id FROM a JOIN a d ON " ++ failing ++ " RIGHT JOIN b ON 1",
                    "SELECT b.id FROM empty e RIGHT JOIN b ON 1 JOIN empty f ON " ++ failing,
                    "SELECT b.id FROM a RIGHT JOIN b ON 1 WHERE coalesce(a.id, abs(-9223372036854775808 + 0 * b.id))",
                    "SELECT e.a FROM a RIGHT JOIN empty e ON 1 WHERE coalesce(a.id, abs(-9223372036854775808 + 0 * coalesce(a.id, 0)))",
                    "SELECT b.id FROM a RIGHT JOIN b ON 1 RIGHT JOIN a c ON 1 WHERE coalesce(b.id, 1) AND coalesce(a.id, abs(-9223372036854775808 + 0 * c.id))",
                    "SELECT coalesce(a.id, abs(-9223372036854775808 + 0 * b.id)) FROM a RIGHT JOIN b ON a.k = b.k",
                    "SELECT sum(k + 9223372036854775804) FROM a FULL JOIN b USING (k)",
                } },
                .{ error.HexTooBig, &.{
                    "SELECT b.id FROM a RIGHT JOIN b ON 0x10000000000000000 OR 1",
                } },
                .{ error.AmbiguousColumn, &.{
                    "SELECT 1 FROM a FULL JOIN b USING (id) FULL JOIN b c USING (k)",
                    "SELECT k FROM a FULL JOIN b ON 1",
                    "SELECT id FROM a RIGHT JOIN b USING (k)",
                    "SELECT rowid FROM a FULL JOIN b USING (k)",
                } },
                .{ error.UnknownJoinColumn, &.{
                    "SELECT 1 FROM a FULL JOIN b USING (nope)",
                    "SELECT 1 FROM a RIGHT JOIN b USING (x)",
                } },
                .{ error.TableNotJoinedYet, &.{
                    "SELECT 1 FROM a JOIN b ON c.id RIGHT JOIN a c ON 1",
                } },
                .{ error.MisusedAggregate, &.{
                    "SELECT 1 FROM a FULL JOIN b ON count(*)",
                } },
                .{ error.UnknownCollation, &.{
                    "SELECT 1 FROM a RIGHT JOIN b ON x = y COLLATE nope",
                } },
                .{ error.DatatypeMismatch, &.{
                    "SELECT 1 FROM a RIGHT JOIN b ON 1 LIMIT 'x'",
                } },
                .{ null, &.{
                    "SELECT b.id FROM a RIGHT JOIN b ON " ++ failing ++ " IN ()",
                    "SELECT b.id FROM a RIGHT JOIN b ON 1 OR " ++ failing,
                    "SELECT b.id FROM a RIGHT JOIN b ON 0.0 AND " ++ failing,
                    "SELECT b.id FROM empty RIGHT JOIN b ON " ++ failing,
                    "SELECT b.id FROM empty FULL JOIN b ON " ++ failing,
                    "SELECT b.id FROM a JOIN b ON 0x10000000000000000 OR 1 RIGHT JOIN w",
                    "SELECT 1 FROM a RIGHT JOIN b ON " ++ failing ++ " WHERE 0",
                    "SELECT b.id FROM empty e JOIN a ON " ++ failing ++ " RIGHT JOIN b ON 1",
                    "SELECT 1 FROM empty e RIGHT JOIN empty f ON 1 JOIN a ON " ++ failing,
                    "SELECT b.id FROM a RIGHT JOIN b ON 1 WHERE coalesce(a.id, 1)",
                    "SELECT b.id FROM a RIGHT JOIN b ON 1 WHERE b.id > 9 AND coalesce(a.id, abs(-9223372036854775808 + 0 * b.id))",
                    "SELECT b.id FROM a RIGHT JOIN b ON 1 JOIN a c ON coalesce(a.id, abs(-9223372036854775808 + 0 * b.id))",
                    "SELECT b.id FROM a RIGHT JOIN b ON 1 RIGHT JOIN a c ON coalesce(b.id, abs(-9223372036854775808 + 0 * c.id))",
                    "SELECT coalesce(a.id, abs(-9223372036854775808 + 0 * b.id)) FROM a RIGHT JOIN b ON 1",
                } },
            }) |case| for (case[1]) |sql| {
                errdefer std.debug.print("sql: {s}\n", .{sql});
                try testing.expectEqual(case[0], (try answer(arena, opened.db, sql)).refusal);
                _ = try compare(arena, space, sqlite3, "joined.db", opened.db, &.{sql}, .any);
            };
            // As many tables as there can be.
            const names = try arena.alloc([]const u8, azito.resolve.max_tables - 1);
            for (names, 0..) |*name, i| name.* = try std.fmt.allocPrint(arena, " NATURAL {s} JOIN a t{d}", .{ if (i % 2 == 0) "FULL" else "RIGHT", i });
            const most = try std.mem.concat(arena, u8, &.{ "SELECT * FROM a", try std.mem.concat(arena, u8, names) });
            _ = try compare(arena, space, sqlite3, "joined.db", opened.db, &.{most}, .any);
        }
    }.run);
}

test "query: a join is refused for the reason of sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions compute some parts at other times.
            if (is_old) return;
            try create(arena, space, sqlite3, "joined.db", joined_tables);
            var opened: Opened = undefined;
            try opened.init(space, "joined.db");
            defer opened.deinit();
            const failing = "abs(-9223372036854775808)";
            const sources = [_][]const u8{
                "SELECT k FROM a, b",                                  "SELECT 1 FROM a JOIN b ON k = 1",                           "SELECT nope FROM a, b",                                                                 "SELECT 1 FROM a JOIN b ON nope(y)",
                "SELECT 1 FROM a JOIN b ON x = y COLLATE nope",        "SELECT 1 FROM a JOIN b ON count(*)",                        "SELECT count(*) FROM a JOIN b ON sum(a.k) > 1",                                         "SELECT 1 FROM a, b WHERE b.k = 0x10000000000000000",
                "SELECT count(*) AS n FROM a JOIN b ON n",             "SELECT 1 FROM a, b GROUP BY 2",                             "SELECT 1 FROM a, b ORDER BY a.nope",                                                    "SELECT 1 FROM a, b HAVING a.k",
                "SELECT 1 FROM a, b LIMIT 'x'",                        "SELECT 1 FROM a, b LIMIT a.id",                             "SELECT 1 FROM a, nope",                                                                 "SELECT z.x FROM a, b",
                // Conditions without a column are computed in the order of the `WHERE` and then each `ON`, before any table is read.
                "SELECT 1 FROM a JOIN b ON " ++ failing,               "SELECT 1 FROM empty JOIN b ON " ++ failing,                 "SELECT 1 FROM a JOIN b ON " ++ failing ++ " WHERE NULL",                                "SELECT 1 FROM a JOIN b ON NULL WHERE " ++ failing,
                "SELECT 1 FROM a JOIN b ON 0.0 JOIN w ON " ++ failing, "SELECT 1 FROM a JOIN b ON " ++ failing ++ " JOIN w ON 0.0",
                    // What is computed for the rows.
                "SELECT abs(-9223372036854775808 + 0 * b.id) FROM a, b",                                 "SELECT abs(-9223372036854775808 + 0 * b.id) FROM a, b WHERE a.id > 5",
                "SELECT sum(9223372036854775807) FROM a, b",           "SELECT x LIKE y ESCAPE 'ab' FROM a, b",                     "SELECT 1 FROM a CROSS JOIN b WHERE +a.id > 5 AND abs(-9223372036854775808 + 0 * b.id)", "SELECT 1 FROM a CROSS JOIN b WHERE +a.id > 2 AND abs(-9223372036854775808 + 0 * b.id)",
            };
            _ = try compare(arena, space, sqlite3, "joined.db", opened.db, &sources, .any);
            for (sources) |sql| {
                errdefer std.debug.print("sql: {s}\n", .{sql});
                if ((try answer(arena, opened.db, sql)).refusal) |err| try testing.expect(err != error.Unsupported);
            }
            // The most tables that there can be.
            const names = try arena.alloc([]const u8, azito.resolve.max_tables - 1);
            for (names, 0..) |*name, i| name.* = try std.fmt.allocPrint(arena, ", a t{d}", .{i});
            const most = try std.mem.concat(arena, u8, &.{ "SELECT count(*) FROM a", try std.mem.concat(arena, u8, names), " WHERE a.id > 5" });
            _ = try compare(arena, space, sqlite3, "joined.db", opened.db, &.{most}, .same);
        }
    }.run);
}

test "query: the rows of a large table can be kept whichever row of another table they are joined with" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            // Only 2 of the 300 notes belong to the first row of `c`. The first 100 are short, and the others are 200,000 bytes together.
            try create(arena, space, sqlite3, "notes.db",
                \\CREATE TABLE c(id INTEGER PRIMARY KEY, name);
                \\INSERT INTO c VALUES (1, 'a'), (2, 'b'), (3, 'c'), (4, 'd'), (5, 'e');
                \\CREATE TABLE o(id INTEGER PRIMARY KEY, cid INT, note TEXT, body TEXT);
                \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 300)
                \\INSERT INTO o SELECT i, CASE WHEN i IN (7, 150) THEN 1 ELSE 2 + i % 4 END,
                \\  printf('%d-%.*c', i * 7919 % 1009, CASE WHEN i <= 100 THEN 1 ELSE 1000 END, 'x'),
                \\  printf('%.*c%d', CASE WHEN i <= 100 THEN 1 ELSE 1000 END, 'y', i) FROM n;
                \\CREATE TABLE w(k TEXT PRIMARY KEY, cid INT) WITHOUT ROWID;
                \\INSERT INTO w SELECT note, cid FROM o;
            );
            var opened: Opened = undefined;
            try opened.init(space, "notes.db");
            defer opened.deinit();
            const db: *azito.Database = try .open(testing.allocator, opened.file, .{ .max_held = 16 * 1024 });
            defer db.close();
            for ([_]struct { usize, []const u8 }{
                // The sort keys, the columns, or both.
                .{ 300, "SELECT c.name, o.note FROM c JOIN o ON o.cid = c.id ORDER BY o.note" },
                .{ 300, "SELECT c.name, o.note FROM o JOIN c ON o.cid = c.id ORDER BY o.note" },
                .{ 300, "SELECT o.body FROM c JOIN o ON o.cid = c.id ORDER BY o.note" },
                .{ 300, "SELECT o.body FROM c JOIN o ON o.cid = c.id ORDER BY o.cid, o.id" },
                .{ 300, "SELECT k FROM c JOIN w ON w.cid = c.id ORDER BY k DESC" },
                .{ 298, "SELECT o.body FROM c JOIN o ON o.cid = c.id WHERE c.id > 1 ORDER BY -o.id" },
                // The conditions need the long text too.
                .{ 300, "SELECT o.note FROM c JOIN o ON o.cid = c.id AND o.note <> c.name ORDER BY o.id + 1" },
                // The long rows of `o` are found with the first row of `c`, but they are not among the first 100. So their columns are read only later.
                .{ 100, "SELECT o.body FROM c, o WHERE c.id < 3 ORDER BY CASE c.id WHEN 1 THEN o.id ELSE -o.id END LIMIT 100" },
                // The table in the middle, and the last one of three.
                .{ 300, "SELECT o.body FROM c JOIN o ON o.cid = c.id JOIN c d ON d.id = 6 - c.id ORDER BY o.note" },
                .{ 300, "SELECT o.body FROM c JOIN c d ON d.id = 6 - c.id JOIN o ON o.cid = d.id ORDER BY o.note" },
                // The terms and the arguments.
                .{ 300, "SELECT o.note, count(*) FROM c JOIN o ON o.cid = c.id GROUP BY o.note ORDER BY o.note" },
                .{ 300, "SELECT o.id, max(o.note), o.body FROM c JOIN o ON o.cid = c.id GROUP BY o.id ORDER BY o.id" },
                .{ 5, "SELECT c.id, count(DISTINCT o.note), max(o.body) FROM c JOIN o ON o.cid = c.id GROUP BY c.id ORDER BY c.id" },
                .{ 1, "SELECT count(DISTINCT o.body) FROM c JOIN o ON o.cid = c.id" },
            }) |case| {
                errdefer std.debug.print("sql: {s}\n", .{case[1]});
                try testing.expectEqual(case[0], try compare(arena, space, sqlite3, "notes.db", db, &.{case[1]}, .same));
            }
            for ([_][]const u8{ "SELECT DISTINCT o.note FROM c JOIN o ON o.cid = c.id", "SELECT DISTINCT o.note FROM o JOIN c ON o.cid = c.id" }) |sql| {
                errdefer std.debug.print("sql: {s}\n", .{sql});
                try testing.expectEqual(300, try compare(arena, space, sqlite3, "notes.db", db, &.{sql}, .any));
            }
            // A row does not add to the limit again for each row that it is joined with.
            for ([_][]const u8{ "SELECT c.id FROM c, c d, o, o p ORDER BY o.id + p.id", "SELECT o.body FROM c, c d, c e, o ORDER BY o.note" }) |sql| {
                try testing.expectEqual(error.TooBig, (try answer(arena, db, sql)).refusal.?);
            }
        }
    }.run);
}

const limited_tables = known_tables ++
    \\CREATE TABLE third(id INTEGER PRIMARY KEY, a);
    \\INSERT INTO third VALUES (1, 1), (2, 2), (3, -9223372036854775808), (4, 4), (5, 5);
;

test "query: the rows of a large table can be kept if each is looked up by its rowid" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "kept.db",
                \\CREATE TABLE a(k);
                \\CREATE TABLE b(id INTEGER PRIMARY KEY, body TEXT);
                \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 300) INSERT INTO b SELECT i, printf('%05d', i * 7 % 300) || printf('%.*c', 2000, 'x') FROM n;
                \\INSERT INTO a SELECT 301 - id FROM b;
            );
            var opened: Opened = undefined;
            try opened.init(space, "kept.db");
            defer opened.deinit();
            const file = try opened.files.openReadOnly();
            defer file.close();
            const db: *azito.Database = try .open(testing.allocator, file, .{ .max_held = 16 * 1024 });
            defer db.close();
            for ([_][]const u8{ "a CROSS JOIN b ON b.id = k", "a LEFT JOIN b ON k = b.id", "a CROSS JOIN b ON +b.id = k" }) |from| {
                const sql = try std.fmt.allocPrint(arena, "SELECT b.id, body FROM {s} ORDER BY body", .{from});
                errdefer std.debug.print("sql: {s}\n", .{sql});
                try testing.expectEqual(300, try compare(arena, space, sqlite3, "kept.db", db, &.{sql}, .same));
            }
            // The same row again adds nothing.
            try testing.expectError(error.TooBig, expectNoRefusal(arena, db, "SELECT b.body || a.k FROM a CROSS JOIN b ON b.id = a.k - a.k + 1 ORDER BY 1"));
        }
    }.run);
}

fn expectNoRefusal(arena: Allocator, db: *azito.Database, sql: []const u8) !void {
    if ((try answer(arena, db, sql)).refusal) |err| return err;
}

test "query: LIMIT and OFFSET have the answers of sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            try create(arena, space, sqlite3, "limited.db", limited_tables);
            var opened: Opened = undefined;
            try opened.init(space, "limited.db");
            defer opened.deinit();
            const common = [_][]const u8{
                "LIMIT 2",                            "LIMIT 0",                             "LIMIT 9",                        "LIMIT 2 OFFSET 1",
                "LIMIT 1, 2",                         "LIMIT 2 OFFSET 4",                    "LIMIT 2 OFFSET 5",               "LIMIT -1 OFFSET -5",
                "LIMIT -1 OFFSET 3",                  "LIMIT 1 OFFSET -1",                   "LIMIT '2'",                      "LIMIT 2.0",
                "LIMIT ' 2 '",                        "LIMIT '2.0'",                         "LIMIT 0.0",                      "LIMIT '0'",
                "LIMIT 1 + 1 OFFSET 3 - 1",           "LIMIT -'2'",                          "LIMIT 1 || 0",                   "LIMIT CAST('2x' AS INT)",
                "LIMIT 1.5",                          "LIMIT NULL",                          "LIMIT 'x'",                      "LIMIT ''",
                "LIMIT '2x'",                         "LIMIT x'32'",                         "LIMIT 9e999",                    "LIMIT 'inf'",
                "LIMIT 1 OFFSET 1.5",                 "LIMIT 1 OFFSET NULL",                 "LIMIT 1 OFFSET 'x'",             "LIMIT -1 OFFSET x'31'",
                "LIMIT 0 OFFSET 'x'",                 "LIMIT 1 OFFSET '1'",                  "LIMIT 1 OFFSET 1.0",             "LIMIT id",
                "LIMIT 1 OFFSET third.id",            "LIMIT z",                             "LIMIT 0 OFFSET nope",            "LIMIT nope()",
                "LIMIT 9223372036854775807",          "LIMIT 9223372036854775808",           "LIMIT -9223372036854775808",     "LIMIT 9223372036854775807 OFFSET 2",
                "LIMIT 1 OFFSET 9223372036854775807", "LIMIT 1 OFFSET -9223372036854775808", "WHERE id <> 2 LIMIT 2 OFFSET 1", "WHERE id > 9 LIMIT 'x'",
                "WHERE 0 LIMIT 'x'",
            };
            var sources: std.ArrayList([]const u8) = .empty;
            for (common) |rest| try sources.append(arena, try std.fmt.allocPrint(arena, "SELECT id, a AS z FROM third {s}", .{rest}));
            try sources.appendSlice(arena, &.{
                "SELECT 1 LIMIT 1",                                   "SELECT 1 LIMIT 0",                              "SELECT 1 LIMIT 1 OFFSET 1",                     "SELECT 1 WHERE 0 LIMIT 'x'",
                "SELECT * FROM k LIMIT 1, 1",                         "SELECT * FROM empty LIMIT 1",                   "SELECT * FROM empty LIMIT NULL",
                // The third row is refused only if it is computed.
                               "SELECT id, abs(a) FROM third LIMIT 2",
                "SELECT id, abs(a) FROM third LIMIT 3",               "SELECT id, abs(a) FROM third LIMIT 2 OFFSET 1", "SELECT id, abs(a) FROM third LIMIT 2 OFFSET 3", "SELECT id FROM third WHERE abs(a) LIMIT 2",
                "SELECT id FROM third WHERE abs(a) LIMIT 1 OFFSET 2",
            });
            if (!is_old) for ([_][]const u8{
                // Whether the rest is computed depends on the limit, which comes first.
                "SELECT 1 FROM third LIMIT " ++ limit_failing,               "SELECT 1 FROM third LIMIT 1 OFFSET " ++ limit_failing,
                "SELECT 1 FROM third LIMIT 0 OFFSET " ++ limit_failing,      "SELECT 1 FROM third WHERE " ++ limit_failing ++ " LIMIT 0",
                "SELECT 1 FROM third WHERE " ++ limit_failing ++ " LIMIT 1", "SELECT 1 FROM third WHERE " ++ limit_failing ++ " LIMIT 'x'",
                "SELECT " ++ limit_failing ++ " LIMIT 0",                    "SELECT " ++ limit_failing ++ " LIMIT 1 OFFSET 1",
                // Real numbers at the edges.
                "SELECT id FROM third LIMIT -0.0",                           "SELECT id FROM third LIMIT '-0.0'",
                "SELECT id FROM third LIMIT -9223372036854775808.0",         "SELECT id FROM third LIMIT '-9223372036854775808.0'",
                "SELECT id FROM third LIMIT 9223372036854774784.0",          "SELECT id FROM third LIMIT 9223372036854775807.0",
                "SELECT id FROM third LIMIT 9e999 - 9e999",                  "SELECT id FROM third LIMIT CAST(x'3200' AS TEXT)",
                "SELECT id FROM third LIMIT true OFFSET true",               "SELECT id FROM third LIMIT 0 AND nope",
                "SELECT id FROM third LIMIT CASE WHEN 1 THEN 2 END",         "SELECT id FROM third LIMIT 0x2",
            }) |sql| try sources.append(arena, sql);
            // `compare` accepts a statement that azito does not support.
            for (sources.items) |sql| {
                errdefer std.debug.print("sql: {s}\n", .{sql});
                const refusal = (try answer(arena, opened.db, sql)).refusal;
                try testing.expect(if (refusal) |err| err != error.Unsupported else true);
            }
            try testing.expect(try compare(arena, space, sqlite3, "limited.db", opened.db, sources.items, .same) > 60);

            // The reasons are those of sqlite3, and the rows are what a reader expects.
            for ([_]struct { []const u8, usize, ?Error }{
                .{ "SELECT id FROM third LIMIT -1 OFFSET -5", 5, null },
                .{ "SELECT id FROM third LIMIT '2'", 2, null },
                .{ "SELECT id FROM third LIMIT 1.5", 0, error.DatatypeMismatch },
                .{ "SELECT id FROM third LIMIT id", 0, error.UnknownColumn },
                .{ "SELECT id, abs(a) FROM third LIMIT 2", 2, null },
                .{ "SELECT id, abs(a) FROM third LIMIT 3", 2, error.IntegerOverflow },
            }) |case| {
                errdefer std.debug.print("sql: {s}\n", .{case[0]});
                const outcome = try answer(arena, opened.db, case[0]);
                try testing.expectEqual(case[1], outcome.rows.len);
                try testing.expectEqual(case[2], outcome.refusal);
            }
        }
    }.run);
}

/// `abs` of the smallest integer, which is refused when it is computed.
const limit_failing = "abs(-9223372036854775808)";

test "query: with a LIMIT, a big table is read only as far as needed" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            // More than 1000 pages. The blob of the first row takes more than 1000 others.
            try create(arena, space, sqlite3, "big.db",
                \\PRAGMA page_size = 1024;
                \\CREATE TABLE t(id INTEGER PRIMARY KEY, a, body);
                \\INSERT INTO t VALUES (1, 'a', zeroblob(1100000));
                \\WITH RECURSIVE n(i) AS (SELECT 2 UNION ALL SELECT i + 1 FROM n WHERE i < 3000) INSERT INTO t SELECT i, i % 7, zeroblob(400) FROM n;
            );
            for ([_]struct { []const u8, bool }{
                .{ "SELECT id, a FROM t", true },
                .{ "SELECT id, a FROM t LIMIT 1", false },
                .{ "SELECT id, a FROM t LIMIT 1 OFFSET 5", false },
                .{ "SELECT id FROM t WHERE a = 6 LIMIT 2", false },
                .{ "SELECT id FROM t LIMIT 0", false },
                .{ "SELECT id FROM t LIMIT 1 OFFSET 2990", true },
                // With the `+`, the condition does not limit the rowid.
                .{ "SELECT id FROM t WHERE +id > 2990 LIMIT 1", true },
                // The blob of a row that is skipped is not read.
                .{ "SELECT body FROM t LIMIT 1", true },
                .{ "SELECT body FROM t LIMIT 1 OFFSET 1", false },
            }) |case| {
                errdefer std.debug.print("sql: {s}\n", .{case[0]});
                var opened: Opened = undefined;
                try opened.init(space, "big.db");
                defer opened.deinit();
                var counted: azito.FaultStorage = .init(testing.allocator, .{ .n = std.math.maxInt(u64), .options = .{ .op = .read } });
                const file = try counted.wrap(try opened.files.openReadOnly());
                defer file.close();
                const db: *azito.Database = try .open(testing.allocator, file, .{});
                defer db.close();
                const before = counted.count;
                _ = try answer(arena, db, case[0]);
                const reads = counted.count - before;
                errdefer std.debug.print("reads: {d}\n", .{reads});
                try testing.expect(if (case[1]) reads > 1000 else reads < 20);
                _ = try compare(arena, space, sqlite3, "big.db", opened.db, &.{case[0]}, .same);
            }
        }
    }.run);
}

const rowid_tables =
    \\CREATE TABLE t(id INTEGER PRIMARY KEY, a);
    \\INSERT INTO t VALUES (1, 10), (2, 20), (3, 30), (5, 50);
    \\CREATE TABLE edges(a);
    \\INSERT INTO edges(rowid, a) VALUES (-9223372036854775808, 1), (-1, 2), (0, 3), (9007199254740993, 4), (9223372036854775807, 5);
    \\CREATE TABLE empty(id INTEGER PRIMARY KEY, a);
;

test "query: conditions on the rowid have the answers of sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "rowid.db", rowid_tables);
            var opened: Opened = undefined;
            try opened.init(space, "rowid.db");
            defer opened.deinit();
            const all: []const i64 = &.{ 1, 2, 3, 5 };
            var sources: std.ArrayList([]const u8) = .empty;
            for ([_]struct { []const u8, []const i64 }{
                .{ "= '1'", &.{1} },
                .{ "= 1.0", &.{1} },
                .{ "= '1.0'", &.{1} },
                .{ "= ' 1 '", &.{1} },
                .{ "= 1.5", &.{} },
                .{ "= '1x'", &.{} },
                .{ "= x'31'", &.{} },
                .{ "= NULL", &.{} },
                .{ "= 4", &.{} },
                .{ "= true", &.{1} },
                .{ "= CAST('2' AS TEXT)", &.{2} },
                .{ "IS 2.0", &.{2} },
                .{ "IS NULL", &.{} },
                .{ "IS TRUE", all },
                .{ "IS NOT 1", &.{ 2, 3, 5 } },
                .{ "> 1.5", &.{ 2, 3, 5 } },
                .{ ">= 1.5", &.{ 2, 3, 5 } },
                .{ "< 2.5", &.{ 1, 2 } },
                .{ "<= '2.5'", &.{ 1, 2 } },
                .{ "> -0.5", all },
                .{ "> 'a'", &.{} },
                .{ ">= x''", &.{} },
                .{ "< 'a'", all },
                .{ "< x''", all },
                .{ "< NULL", &.{} },
                .{ "< 9223372036854775808", all },
                .{ "> 9223372036854775807", &.{} },
                .{ "< -9223372036854775808", &.{} },
                .{ "> -9e999", all },
                .{ "< -9e999", &.{} },
                .{ "BETWEEN '2' AND 3.5", &.{ 2, 3 } },
                .{ "BETWEEN 3 AND 2", &.{} },
                .{ "BETWEEN 2 AND NULL", &.{} },
                .{ "NOT BETWEEN 2 AND 3", &.{ 1, 5 } },
                .{ "IN (1, '2', 3.0, 'x', NULL)", &.{ 1, 2, 3 } },
                .{ "IN (5, 1, 5, 4)", &.{ 1, 5 } },
                .{ "IN ('2')", &.{2} },
                .{ "IN ()", &.{} },
                .{ "NOT IN (1, 2)", &.{ 3, 5 } },
                .{ "= 1 OR id = '5'", &.{ 1, 5 } },
                .{ "> 1 AND id < 5 AND id > 2", &.{3} },
                .{ "= 3 AND a = 30", &.{3} },
                .{ "= 3 AND a = 31", &.{} },
                .{ "= a / 10 AND id > 2", &.{ 3, 5 } },
            }) |case| for ([_][]const u8{ "rowid", "id", "z", "id COLLATE nocase" }) |name| {
                const sql = try std.fmt.allocPrint(arena, "SELECT id, a, id AS z FROM t WHERE {s} {s}", .{ name, case[0] });
                try expectIds(arena, opened.db, case[1], sql);
                try sources.append(arena, sql);
                try sources.append(arena, try std.fmt.allocPrint(arena, "{s} ORDER BY id DESC", .{sql}));
                try sources.append(arena, try std.fmt.allocPrint(arena, "{s} ORDER BY id DESC LIMIT 1 OFFSET 1", .{sql}));
                try sources.append(arena, try std.fmt.allocPrint(arena, "{s} ORDER BY a % 3, id", .{sql}));
            };
            for ([_]struct { []const u8, []const i64 }{
                .{ "+id = '1'", &.{} },
                .{ "+id = 1", &.{1} },
                .{ "'1' = id", &.{1} },
                .{ "2.5 > id", &.{ 1, 2 } },
                .{ "'a' > id", all },
                .{ "3 <= id", &.{ 3, 5 } },
                .{ "(id < 3) COLLATE nocase", &.{ 1, 2 } },
                .{ "(id = 1 OR a = 50) AND id IN (1, 2, 5)", &.{ 1, 5 } },
            }) |case| {
                const sql = try std.fmt.allocPrint(arena, "SELECT id FROM t WHERE {s}", .{case[0]});
                try expectIds(arena, opened.db, case[1], sql);
                try sources.append(arena, sql);
            }
            // The rowids at both ends, and those that a real number cannot hold.
            const values = [_][]const u8{ "-9223372036854775808", "-9223372036854775807", "-1", "-0.0", "0.5", "9007199254740992.0", "9007199254740993", "9223372036854775806", "9223372036854775807", "9223372036854775807.0", "-9223372036854775808.0", "'9223372036854775807'", "'-9223372036854775809'" };
            for (values) |value| for ([_][]const u8{ "=", "<", "<=", ">", ">=" }) |operator| for ([_][]const u8{ "", " DESC" }) |direction| {
                try sources.append(arena, try std.fmt.allocPrint(arena, "SELECT rowid, a FROM edges WHERE rowid {s} {s} ORDER BY rowid{s}", .{ operator, value, direction }));
            };
            try testing.expect(try compare(arena, space, sqlite3, "rowid.db", opened.db, sources.items, .same) > 1000);
        }
    }.run);
}

/// Checks the first column of the rows.
fn expectIds(arena: Allocator, db: *azito.Database, expected: []const i64, sql: []const u8) !void {
    errdefer std.debug.print("sql: {s}\n", .{sql});
    const outcome = try answer(arena, db, sql);
    try testing.expectEqual(null, outcome.refusal);
    try testing.expectEqual(expected.len, outcome.rows.len);
    for (expected, outcome.rows) |id, row| try testing.expectEqual(id, row[0].integer);
}

test "query: a statement with a condition on the rowid is refused only for what sqlite3 computes" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions compute some parts at other times.
            if (is_old) return;
            try create(arena, space, sqlite3, "rowid.db", rowid_tables);
            var opened: Opened = undefined;
            try opened.init(space, "rowid.db");
            defer opened.deinit();
            const failing = limit_failing;
            // Refused for the row 3 only.
            const at_three = "abs(CASE WHEN id=3 THEN -9223372036854775807-1 ELSE id END) > 0";
            for ([_]struct { []const u8, []const i64, ?Error }{
                // The other conditions are not computed for the rows that are left out.
                .{ "t WHERE " ++ at_three ++ " AND id < 3", &.{ 1, 2 }, null },
                .{ "t WHERE " ++ at_three ++ " AND id BETWEEN 1 AND 2", &.{ 1, 2 }, null },
                .{ "t WHERE " ++ at_three ++ " AND id = 5", &.{5}, null },
                .{ "t WHERE " ++ at_three ++ " AND id IN (1, 5) ORDER BY id DESC", &.{ 5, 1 }, null },
                .{ "t WHERE " ++ at_three ++ " AND (id = 1 OR id = 5)", &.{ 1, 5 }, null },
                .{ "t WHERE " ++ at_three ++ " AND (id < 2 OR id > 3)", &.{ 1, 5 }, null },
                .{ "t WHERE " ++ at_three ++ " AND (id = 1 OR (id = 2 AND a = 20))", &.{ 1, 2 }, null },
                .{ "t WHERE " ++ at_three ++ " AND id > 3 ORDER BY id DESC", &.{5}, null },
                .{ "t WHERE " ++ at_three ++ " AND id = NULL", &.{}, null },
                .{ "t WHERE " ++ at_three ++ " AND id <= 3", &.{ 1, 2 }, error.IntegerOverflow },
                .{ "t WHERE " ++ at_three ++ " AND +id < 3", &.{ 1, 2 }, error.IntegerOverflow },
                .{ "t WHERE " ++ at_three ++ " AND id <> 3", &.{ 1, 2 }, error.IntegerOverflow },
                // The value that finds the first row is computed even if there are no rows.
                .{ "empty WHERE id = " ++ failing, &.{}, error.IntegerOverflow },
                .{ "empty WHERE id IN (1, " ++ failing ++ ")", &.{}, error.IntegerOverflow },
                .{ "empty WHERE id = 1 OR id = " ++ failing, &.{}, error.IntegerOverflow },
                .{ "empty WHERE id > " ++ failing, &.{}, error.IntegerOverflow },
                .{ "empty WHERE id BETWEEN " ++ failing ++ " AND 0", &.{}, error.IntegerOverflow },
                .{ "empty WHERE id < " ++ failing ++ " ORDER BY id DESC", &.{}, error.IntegerOverflow },
                .{ "t WHERE id = 9 AND id = " ++ failing, &.{}, error.IntegerOverflow },
                .{ "t WHERE id = 9 AND id > " ++ failing, &.{}, error.IntegerOverflow },
                .{ "t WHERE id IN (1, " ++ failing ++ ") AND id = 9", &.{}, error.IntegerOverflow },
                // That for the other end needs a first row.
                .{ "empty WHERE id < " ++ failing, &.{}, null },
                .{ "empty WHERE id > " ++ failing ++ " ORDER BY id DESC", &.{}, null },
                .{ "t WHERE a = 9 AND id < " ++ failing, &.{}, error.IntegerOverflow },
                .{ "t WHERE id > 9 AND id < " ++ failing, &.{}, null },
                .{ "t WHERE id BETWEEN 9 AND " ++ failing, &.{}, null },
                .{ "t WHERE a = 9 AND id BETWEEN 2 AND " ++ failing, &.{}, error.IntegerOverflow },
                // The others are computed for the rows that are found.
                .{ "t WHERE id > 9 AND id > " ++ failing, &.{}, null },
                .{ "t WHERE id > " ++ failing ++ " AND id > 9", &.{}, error.IntegerOverflow },
                .{ "t WHERE id > 2 AND id > " ++ failing, &.{}, error.IntegerOverflow },
                .{ "t WHERE id IN (7, 8) AND id IN (9, " ++ failing ++ ")", &.{}, null },
                .{ "t WHERE 0 AND id = " ++ failing, &.{}, null },
                .{ "t WHERE id = " ++ failing ++ " LIMIT 0", &.{}, null },
                // Of an OR, only the values that a row needs are computed, unless it is a list of equal signs.
                .{ "empty WHERE id < " ++ failing ++ " OR id > 5", &.{}, null },
                .{ "empty WHERE id < " ++ failing ++ " OR id > 5 ORDER BY id DESC", &.{}, null },
                .{ "empty WHERE id = 1 OR id < " ++ failing, &.{}, null },
                .{ "empty WHERE id > 0 OR id > " ++ failing ++ " ORDER BY id DESC", &.{}, null },
                .{ "empty WHERE id IN (1) OR id = 2 OR id = " ++ failing ++ " ORDER BY id DESC", &.{}, error.IntegerOverflow },
                .{ "t WHERE id = 1 OR id = " ++ failing ++ " LIMIT 1", &.{}, error.IntegerOverflow },
                .{ "t WHERE id > 0 OR id > " ++ failing ++ " LIMIT 1", &.{1}, null },
                .{ "t WHERE id > 0 OR id > " ++ failing ++ " ORDER BY id", &.{ 1, 2, 3, 5 }, null },
                .{ "t WHERE id > 0 OR id > " ++ failing ++ " ORDER BY id DESC", &.{ 5, 3, 2, 1 }, null },
                .{ "t WHERE id = 1 OR id > " ++ failing, &.{1}, error.IntegerOverflow },
                .{ "t WHERE id = 1 OR id > " ++ failing ++ " ORDER BY id DESC", &.{}, error.IntegerOverflow },
                .{ "t WHERE id = 5 OR id > " ++ failing ++ " ORDER BY id DESC", &.{5}, error.IntegerOverflow },
                .{ "t WHERE id = 1 OR id IS " ++ failing, &.{1}, error.IntegerOverflow },
                .{ "t WHERE id = 1 OR id IN (2, " ++ failing ++ ") LIMIT 1", &.{1}, null },
                .{ "t WHERE id = 1 OR (id = " ++ failing ++ " AND a = 1)", &.{1}, error.IntegerOverflow },
                .{ "t WHERE id = 1 OR id BETWEEN 2 AND " ++ failing, &.{1}, error.IntegerOverflow },
                .{ "t WHERE (id > 0 OR id > " ++ failing ++ ") AND id > 1", &.{ 2, 3, 5 }, null },
                .{ "t WHERE (id > 0 OR id > " ++ failing ++ ") AND id IN (1, 2) ORDER BY id DESC", &.{ 2, 1 }, null },
                // Next to an IS, the others are computed for the row that is found.
                .{ "t WHERE id IS 9 AND id > " ++ failing, &.{}, null },
                .{ "t WHERE id IS 1 AND id > " ++ failing, &.{}, error.IntegerOverflow },
                .{ "t WHERE id IN (8, " ++ failing ++ ") AND id IS 9", &.{}, null },
            }) |case| {
                // These are compared as statements alone, with the rows before the one that is refused.
                const sql = try std.fmt.allocPrint(arena, "SELECT id FROM {s}", .{case[0]});
                errdefer std.debug.print("sql: {s}\n", .{sql});
                var log: Io.Writer.Allocating = .init(arena);
                errdefer std.debug.print("{s}", .{log.written()});
                const outcome = try answer(arena, opened.db, sql);
                const expected = try statements.run(arena, space, sqlite3, "rowid.db", &.{.{ .sql = sql, .columns = 1 }}, &log.writer);
                try testing.expectEqualDeep(expected[0].rows, outcome.rows);
                if (outcome.refusal) |err| try expectReason(err, expected[0].refusal) else try testing.expectEqual(null, expected[0].refusal);
                try testing.expectEqual(case[2], outcome.refusal);
                try testing.expectEqual(case[1].len, outcome.rows.len);
                for (case[1], outcome.rows) |id, row| try testing.expectEqual(id, row[0].integer);
            }
        }
    }.run);
}

test "query: next to an equal rowid, the other conditions are refused only for what sqlite3 computes" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions compute some parts at other times.
            if (is_old) return;
            try create(arena, space, sqlite3, "rowid.db", rowid_tables);
            var opened: Opened = undefined;
            try opened.init(space, "rowid.db");
            defer opened.deinit();
            const others = [_][]const u8{
                "id = {F}",            "id IS {F}",           "id > {F}",             "id < {F}",             "id IN (1, {F})",                  "id IN ({F}, 1)",
                "id IN (1, 9, {F})",   "id IN ({F})",         "id BETWEEN 5 AND {F}", "id BETWEEN {F} AND 5", "id = 1 OR id = {F}",              "id = {F} OR id = 1",
                "id = 1 OR id > {F}",  "id > 5 OR id < {F}",  "id < 5 OR id IS {F}",  "id > 2 OR id > {F}",   "id = 9 OR id IN (8, {F})",        "id = 1 OR id BETWEEN 5 AND {F}",
                "id > 5 AND id > {F}", "id > {F} AND id > 5", "id = 1 AND id < {F}",  "id IS 1 AND id < {F}", "(id = 1 AND id > {F}) OR id = 9", "id = 9 AND id > {F}",
                "id < {F} AND id = 9", "id = {F} AND id = 8", "id = 8 AND id = {F}",
            };
            var list: std.ArrayList(statements.Statement) = .empty;
            for ([_][]const u8{ "1", "9", "'1'", "1.5", "'a'", "NULL" }) |value| for (others) |form| for ([_][]const u8{ "t", "empty" }) |table| {
                const other = try std.mem.replaceOwned(u8, arena, form, "{F}", limit_failing);
                for ([_][2][]const u8{ .{ try std.fmt.allocPrint(arena, "id = {s}", .{value}), try std.fmt.allocPrint(arena, "({s})", .{other}) }, .{ try std.fmt.allocPrint(arena, "({s})", .{other}), try std.fmt.allocPrint(arena, "id = {s}", .{value}) } }) |sides| {
                    try list.append(arena, .{ .sql = try std.fmt.allocPrint(arena, "SELECT id FROM {s} WHERE {s} AND {s}", .{ table, sides[0], sides[1] }), .columns = 1 });
                }
            };
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}", .{log.written()});
            const answers = try statements.run(arena, space, sqlite3, "rowid.db", list.items, &log.writer);
            var refused: usize = 0;
            var different: usize = 0;
            for (list.items, answers) |statement, expected| {
                const outcome = try answer(arena, opened.db, statement.sql);
                expectSameOrder(arena, expected.rows, expected.refusal, outcome) catch {
                    std.debug.print("sql: {s}\nsqlite3: {any} {?s}\nazito: {any}\n", .{ statement.sql, expected.rows, expected.refusal, outcome });
                    different += 1;
                };
                refused += @intFromBool(outcome.refusal != null);
            }
            try testing.expectEqual(0, different);
            // The comparison means little if all are refused, or none.
            try testing.expect(refused > 100);
            try testing.expect(list.items.len - refused > 100);
        }
    }.run);
}

test "query: a condition on the rowid reads only the pages from the root to the rows" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            for ([_]usize{ 1_000, 30_000 }, [_]usize{ 2, 3 }) |row_count, expected_depth| {
                const database = try std.fmt.allocPrint(arena, "deep-{d}.db", .{row_count});
                // Only the even rowids, so that the odd ones are missing. There are at most 9 rows on a page.
                try create(arena, space, sqlite3, database, try std.fmt.allocPrint(arena,
                    \\PRAGMA page_size = 1024;
                    \\CREATE TABLE t(id INTEGER PRIMARY KEY, body);
                    \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < {d}) INSERT INTO t SELECT i * 2, zeroblob(100) FROM n;
                , .{row_count}));
                var opened: Opened = undefined;
                try opened.init(space, database);
                defer opened.deinit();
                const depth = depth: {
                    var cursor = try (try opened.db.table("t")).cursor();
                    defer cursor.deinit();
                    try testing.expect(try cursor.first());
                    break :depth cursor.tree.rows.path.depth;
                };
                try testing.expectEqual(expected_depth, depth);
                for ([_]struct { []const u8, usize, usize }{
                    // The most pages to read, and the rows.
                    .{ "id = 2", depth, 1 },
                    .{ "id = 1000", depth, 1 },
                    .{ "id = '1000' AND length(body) = 100", depth, 1 },
                    .{ "body IS NULL AND rowid IS 1000.0", depth, 0 },
                    .{ "id = 1000 ORDER BY body", depth, 1 },
                    .{ "id = 1000 ORDER BY id DESC", depth, 1 },
                    .{ "id = 1000 OR id = 1500", 2 * depth, 2 },
                    .{ "id IN (1000, 1998, 6)", 3 * depth, 3 },
                    // The search for a rowid that is missing can go on to the next page.
                    .{ "id = 1001", 2 * depth, 0 },
                    .{ "id = 999999999", depth, 0 },
                    .{ "id BETWEEN 1000 AND 1018", depth + 4, 10 },
                    .{ "id > 1000 AND id <= 1020 ORDER BY id DESC", depth + 4, 10 },
                    .{ "id > 100 LIMIT 5", depth + 2, 5 },
                    .{ "id < 1.5", depth, 0 },
                    .{ "id = 1.5", 0, 0 },
                }) |case| {
                    const sql = try std.fmt.allocPrint(arena, "SELECT id FROM t WHERE {s}", .{case[0]});
                    errdefer std.debug.print("sql: {s}\n", .{sql});
                    var counted: azito.FaultStorage = .init(testing.allocator, .{ .n = std.math.maxInt(u64), .options = .{ .op = .read } });
                    const file = try counted.wrap(try opened.files.openReadOnly());
                    defer file.close();
                    const db: *azito.Database = try .open(testing.allocator, file, .{});
                    defer db.close();
                    const before = counted.count;
                    const outcome = try answer(arena, db, sql);
                    // One more for the header of the file.
                    const pages = counted.count - before - 1;
                    errdefer std.debug.print("{d} rows, depth {d}: {d} pages\n", .{ row_count, depth, pages });
                    try testing.expectEqual(null, outcome.refusal);
                    try testing.expectEqual(case[2], outcome.rows.len);
                    try testing.expect(pages <= case[1]);
                    _ = try compare(arena, space, sqlite3, database, opened.db, &.{sql}, .same);
                }
            }
        }
    }.run);
}

const indexed_tables =
    \\CREATE TABLE t(id INTEGER PRIMARY KEY, n INT, s TEXT, c TEXT COLLATE NOCASE, r REAL, v);
    \\INSERT INTO t VALUES (1, 5, '5', 'Ab', 1.0, 5), (2, NULL, NULL, NULL, NULL, NULL), (3, 'abc', 'abc', 'AB', 1.5, '5'), (4, 7, '05', 'b', 9007199254740992.0, 5.0);
    \\INSERT INTO t VALUES (5, 5, '5.0', 'ab', 2, x'35'), (6, x'35', x'35', 'B ', -0.0, 'abc'), (7, 9007199254740993, '7', '', '1e400', 9007199254740993), (8, -1.5, 'Abc', 'a', NULL, 9007199254740992.0);
    \\CREATE INDEX tn ON t(n);
    \\CREATE INDEX ts ON t(s);
    \\CREATE INDEX tc ON t(c);
    \\CREATE INDEX tr ON t(r);
    \\CREATE INDEX tv ON t(v);
    \\CREATE TABLE p(id INTEGER PRIMARY KEY, a INT, b TEXT, d INT);
    \\INSERT INTO p VALUES (1, 1, 'x', 10), (2, 1, 'y', 20), (3, 1, NULL, 30), (4, 2, 'x', 40), (5, 2, 'y', NULL), (6, NULL, 'x', 60), (7, NULL, NULL, 70), (8, 1, 'y', 80), (9, 3, 'z', 90);
    \\CREATE INDEX pabd ON p(a, b DESC, d);
    \\CREATE TABLE u(a INT UNIQUE, b TEXT COLLATE RTRIM, c, UNIQUE(b, a DESC));
    \\INSERT INTO u VALUES (1, 'x', 1), (2, 'x ', 2), (NULL, 'x', 3), (NULL, NULL, 4), (3, 'y', 5);
    \\ALTER TABLE u ADD COLUMN later INT DEFAULT 7;
    \\INSERT INTO u VALUES (4, 'X', 6, 8), (5, 'y  ', 7, NULL);
    \\CREATE INDEX ul ON u(later);
    \\CREATE TABLE w(k TEXT PRIMARY KEY, n INT, UNIQUE(n)) WITHOUT ROWID;
    \\INSERT INTO w VALUES ('a', 1), ('b', 2), ('c', NULL);
    \\CREATE TABLE odd(id INTEGER PRIMARY KEY, a, b);
    \\INSERT INTO odd VALUES (1, 1, 'x'), (2, 2, 'x'), (3, 1, 'X');
    \\CREATE INDEX oa ON odd(a) WHERE b = 'x';
    \\CREATE INDEX ob ON odd(b COLLATE nocase, a);
    \\CREATE INDEX ol ON odd(length(b));
;

test "query: conditions on indexed columns have the answers of sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "indexed.db", indexed_tables);
            var opened: Opened = undefined;
            try opened.init(space, "indexed.db");
            defer opened.deinit();
            var unordered: std.ArrayList([]const u8) = .empty;
            var ordered: std.ArrayList([]const u8) = .empty;
            for ([_]struct { []const u8, []const i64 }{
                // The collation of the index, and others.
                .{ "t WHERE c = 'AB'", &.{ 1, 3, 5 } },
                .{ "t WHERE c = 'AB' COLLATE BINARY", &.{3} },
                .{ "t WHERE c COLLATE RTRIM = 'B'", &.{6} },
                .{ "t WHERE c IN ('A', 'B')", &.{ 4, 8 } },
                .{ "u WHERE b = 'x'", &.{ 1, 2, 3 } },
                .{ "u WHERE b = 'x   ' AND a = 2.0", &.{2} },
                .{ "odd WHERE b = 'x'", &.{ 1, 2 } },
                .{ "odd WHERE b = 'x' COLLATE nocase AND a = 1", &.{ 1, 3 } },
                // The value is converted as by the column, but the column is not.
                .{ "t WHERE s = 5", &.{1} },
                .{ "t WHERE s = CAST(5 AS INT)", &.{ 1, 4, 5 } },
                .{ "t WHERE s IN (CAST(5 AS INT))", &.{1} },
                .{ "t WHERE s = x'35'", &.{6} },
                .{ "t WHERE n = '5'", &.{ 1, 5 } },
                .{ "t WHERE n = ' 5.0 '", &.{ 1, 5 } },
                .{ "t WHERE n = CAST(5 AS TEXT)", &.{ 1, 5 } },
                .{ "t WHERE n = 'abc'", &.{3} },
                .{ "t WHERE n = x'35'", &.{6} },
                .{ "t WHERE n = 9007199254740992.0", &.{} },
                .{ "t WHERE r = 9007199254740993", &.{} },
                .{ "t WHERE r = '9007199254740992'", &.{4} },
                .{ "t WHERE r = 0", &.{6} },
                .{ "t WHERE r = 9e999", &.{7} },
                .{ "t WHERE v = 5", &.{ 1, 4 } },
                .{ "t WHERE v = '5'", &.{3} },
                .{ "t WHERE v = CAST(5 AS TEXT)", &.{3} },
                .{ "t WHERE v = CAST('5' AS INT)", &.{ 1, 3, 4 } },
                .{ "t WHERE v IN (5, '5', x'35')", &.{ 1, 3, 4, 5 } },
                .{ "t WHERE v = 9007199254740993", &.{7} },
                // Each row comes once.
                .{ "p WHERE a IN (1, 1.0, '1', NULL)", &.{ 1, 2, 3, 8 } },
                .{ "p WHERE a IN (3, 1) AND b IN ('z', 'y', 'y')", &.{ 2, 8, 9 } },
                // NULL.
                .{ "p WHERE a = NULL", &.{} },
                .{ "p WHERE a IS NULL", &.{ 6, 7 } },
                .{ "p WHERE a ISNULL AND b IS NULL", &.{7} },
                .{ "p WHERE NULL IS a AND b = 'x'", &.{6} },
                .{ "p WHERE a IS ?", &.{ 6, 7 } },
                .{ "p WHERE a IS (9e999 - 9e999)", &.{ 6, 7 } },
                .{ "p WHERE a IN (NULL)", &.{} },
                .{ "p WHERE a = 2 AND b = 'y' AND d IS NULL", &.{5} },
                .{ "u WHERE a IS NULL", &.{ 3, 4 } },
                // The first columns of the index, and conditions that no index helps with.
                .{ "p WHERE a = 1", &.{ 1, 2, 3, 8 } },
                .{ "p WHERE b = 'y' AND a = 1", &.{ 2, 8 } },
                .{ "p WHERE a = 1 AND d = 80", &.{8} },
                .{ "p WHERE a = 1 AND b IS NOT NULL AND d > 10", &.{ 2, 8 } },
                .{ "p WHERE b = 'x'", &.{ 1, 4, 6 } },
                .{ "p WHERE +a = 1", &.{ 1, 2, 3, 8 } },
                .{ "p WHERE a = 1 OR b = 'z'", &.{ 1, 2, 3, 8, 9 } },
                .{ "p WHERE a = 1 AND a = 2", &.{} },
                .{ "p WHERE a = 1 AND a IN (1, 2)", &.{ 1, 2, 3, 8 } },
                .{ "p NOT INDEXED WHERE a = 1", &.{ 1, 2, 3, 8 } },
                .{ "odd WHERE a = 1", &.{ 1, 3 } },
                .{ "odd WHERE length(b) = 1 AND a = 2", &.{2} },
                // Beside the rowid.
                .{ "p WHERE a = 1 AND id > 2", &.{ 3, 8 } },
                .{ "p WHERE a = 1 AND id BETWEEN 2 AND 3", &.{ 2, 3 } },
                .{ "p WHERE a = 1 AND id > 8", &.{} },
                .{ "p WHERE a = 1 AND id = 8", &.{8} },
                .{ "p WHERE a = 1 AND id IN (1, 4, 8)", &.{ 1, 8 } },
                .{ "p WHERE a = 1 AND (id < 2 OR id > 7)", &.{ 1, 8 } },
                // Rows that are older than the column.
                .{ "u WHERE later = 7", &.{ 1, 2, 3, 4, 5 } },
                .{ "u WHERE later IS NULL", &.{7} },
            }) |case| {
                const sql = try std.fmt.allocPrint(arena, "SELECT rowid, * FROM {s}", .{case[0]});
                try expectIds(arena, opened.db, case[1], sql);
                try unordered.append(arena, sql);
                for ([_][]const u8{ "", " DESC", " LIMIT 2", " DESC LIMIT 1 OFFSET 1" }) |end| try ordered.append(arena, try std.fmt.allocPrint(arena, "{s} ORDER BY rowid{s}", .{ sql, end }));
                for ([_][]const u8{ "min(rowid)", "max(rowid)", "count(*), sum(rowid)", "max(rowid), *", "DISTINCT count(*)" }) |result| try ordered.append(arena, try std.fmt.allocPrint(arena, "SELECT {s} FROM {s}", .{ result, case[0] }));
                try ordered.append(arena, try std.fmt.allocPrint(arena, "SELECT rowid, count(*) FROM {s} GROUP BY rowid ORDER BY rowid DESC", .{case[0]}));
            }
            try unordered.append(arena, "SELECT * FROM w WHERE n = 2");
            try unordered.append(arena, "SELECT * FROM w WHERE n IS NULL");
            try unordered.append(arena, "SELECT p.id, t.id FROM p, t WHERE p.a = 1 AND t.n = 5");
            try ordered.append(arena, "SELECT a, count(*) FROM p GROUP BY a HAVING a = 1");
            try testing.expect(try compare(arena, space, sqlite3, "indexed.db", opened.db, unordered.items, .any) > 100);
            try testing.expect(try compare(arena, space, sqlite3, "indexed.db", opened.db, ordered.items, .same) > 500);
        }
    }.run);
}

test "query: ranges of indexed columns have the answers of sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "ranges.db", indexed_tables);
            var opened: Opened = undefined;
            try opened.init(space, "ranges.db");
            defer opened.deinit();
            var unordered: std.ArrayList([]const u8) = .empty;
            var ordered: std.ArrayList([]const u8) = .empty;
            for ([_]struct { []const u8, []const i64 }{
                // NULL is in no range, and every text and blob comes after the numbers.
                .{ "t WHERE n < 5", &.{8} },
                .{ "t WHERE n <= 5", &.{ 1, 5, 8 } },
                .{ "t WHERE n > 5", &.{ 3, 4, 6, 7 } },
                .{ "t WHERE n >= 5", &.{ 1, 3, 4, 5, 6, 7 } },
                .{ "t WHERE 5 > n", &.{8} },
                .{ "t WHERE 5 <= n", &.{ 1, 3, 4, 5, 6, 7 } },
                .{ "t WHERE n > x'35'", &.{} },
                .{ "t WHERE n < 'abd'", &.{ 1, 3, 4, 5, 7, 8 } },
                .{ "t WHERE n >= 5 AND n <= NULL", &.{} },
                .{ "t WHERE n > NULL", &.{} },
                .{ "t WHERE n < ?", &.{} },
                .{ "t WHERE n > (9e999 - 9e999)", &.{} },
                .{ "t WHERE n BETWEEN 5 AND 7", &.{ 1, 4, 5 } },
                .{ "t WHERE n BETWEEN 7 AND 5", &.{} },
                .{ "t WHERE n BETWEEN NULL AND 5", &.{} },
                .{ "t WHERE n NOT BETWEEN 5 AND 7", &.{ 3, 6, 7, 8 } },
                .{ "t WHERE NOT n > 5", &.{ 1, 5, 8 } },
                .{ "t WHERE n BETWEEN 5 AND id", &.{5} },
                .{ "t WHERE n BETWEEN id AND 5 + 2", &.{ 1, 4, 5 } },
                // All limits count.
                .{ "t WHERE n > 1 AND n > 5 AND n >= 5 AND n < 'x' AND n < 8", &.{4} },
                .{ "t WHERE n > 5 AND n < 5", &.{} },
                .{ "t WHERE n >= 5 AND n <= 5", &.{ 1, 5 } },
                .{ "t WHERE n > 1 AND n = 7", &.{4} },
                .{ "t WHERE n > 5 AND n IS NULL", &.{} },
                // The value is converted as by the column, but the column is not.
                .{ "t WHERE n < '5'", &.{8} },
                .{ "t WHERE n >= ' 7.0 '", &.{ 3, 4, 6, 7 } },
                .{ "t WHERE n > 9007199254740992.0", &.{ 3, 6, 7 } },
                .{ "t WHERE n < 9007199254740993", &.{ 1, 4, 5, 8 } },
                .{ "t WHERE s > 5", &.{ 3, 5, 6, 7, 8 } },
                .{ "t WHERE s <= 5", &.{ 1, 4 } },
                .{ "t WHERE s > CAST(5 AS INT)", &.{ 3, 6, 7, 8 } },
                .{ "t WHERE s BETWEEN 'A' AND 'b'", &.{ 3, 8 } },
                .{ "t WHERE s > x''", &.{6} },
                .{ "t WHERE r > 1", &.{ 3, 4, 5, 7 } },
                .{ "t WHERE r >= 9007199254740992", &.{ 4, 7 } },
                .{ "t WHERE r >= 9007199254740993", &.{7} },
                .{ "t WHERE r < 0", &.{} },
                .{ "t WHERE r <= 0", &.{6} },
                .{ "t WHERE r < 9e999", &.{ 1, 3, 4, 5, 6 } },
                .{ "t WHERE v > 5", &.{ 3, 5, 6, 7, 8 } },
                .{ "t WHERE v > '5'", &.{ 5, 6 } },
                .{ "t WHERE v < '5'", &.{ 1, 4, 7, 8 } },
                .{ "t WHERE v > 9007199254740992", &.{ 3, 5, 6, 7 } },
                .{ "t WHERE v < 9007199254740992.0", &.{ 1, 4 } },
                .{ "t WHERE v <= CAST('5' AS INT)", &.{ 1, 3, 4 } },
                .{ "t WHERE v BETWEEN CAST('5' AS INT) AND 9", &.{ 1, 4 } },
                // The collation of the index, and others.
                .{ "t WHERE c > 'AB'", &.{ 4, 6 } },
                .{ "t WHERE c < 'ab'", &.{ 7, 8 } },
                .{ "t WHERE c BETWEEN 'A' AND 'B'", &.{ 1, 3, 4, 5, 8 } },
                .{ "t WHERE c BETWEEN 'a' COLLATE BINARY AND 'B'", &.{ 4, 5, 8 } },
                .{ "t WHERE c BETWEEN 'a' AND 'B' COLLATE BINARY", &.{ 1, 3 } },
                .{ "t WHERE c > 'AB' COLLATE BINARY", &.{ 1, 4, 5, 6, 8 } },
                .{ "t WHERE c COLLATE RTRIM <= 'B'", &.{ 1, 3, 6, 7 } },
                .{ "u WHERE b <= 'x'", &.{ 1, 2, 3, 6 } },
                .{ "u WHERE b > 'x   '", &.{ 5, 7 } },
                .{ "u WHERE b = 'x' AND a < 2", &.{1} },
                .{ "u WHERE b = 'x ' AND a >= 1", &.{ 1, 2 } },
                .{ "odd WHERE b >= 'x'", &.{ 1, 2 } },
                .{ "odd WHERE b >= 'x' COLLATE nocase", &.{ 1, 2, 3 } },
                .{ "odd WHERE b = 'x' COLLATE nocase AND a > 1", &.{2} },
                .{ "odd WHERE a > 0", &.{ 1, 2, 3 } },
                .{ "odd WHERE length(b) > 0 AND a < 2", &.{ 1, 3 } },
                // After other columns, in both directions.
                .{ "p WHERE a = 1 AND b < 'y'", &.{1} },
                .{ "p WHERE a = 1 AND b <= 'y'", &.{ 1, 2, 8 } },
                .{ "p WHERE a = 1 AND b > 'x'", &.{ 2, 8 } },
                .{ "p WHERE a = 1 AND b >= 'x' AND b < 'y'", &.{1} },
                .{ "p WHERE a IN (1, 2, 3, NULL) AND b BETWEEN 'y' AND 'z'", &.{ 2, 5, 8, 9 } },
                .{ "p WHERE a = 1 AND b = 'y' AND d > 20", &.{8} },
                .{ "p WHERE a = 2 AND b = 'y' AND d < 100", &.{} },
                .{ "p WHERE a IS NULL AND b > 'a'", &.{6} },
                .{ "p WHERE a = 1 AND b > NULL", &.{} },
                .{ "p WHERE a > 1 AND b = 'x'", &.{4} },
                .{ "p WHERE a > 1 AND b > 'x'", &.{ 5, 9 } },
                .{ "p WHERE a < 2 AND d >= 20", &.{ 2, 3, 8 } },
                .{ "p WHERE a = 1 AND d > 10", &.{ 2, 3, 8 } },
                .{ "p WHERE a IN (1, 3) AND a > 1", &.{9} },
                // No index helps with these.
                .{ "p WHERE b > 'x'", &.{ 2, 5, 8, 9 } },
                .{ "p WHERE +a > 1", &.{ 4, 5, 9 } },
                .{ "p WHERE a > 2 OR b = 'y'", &.{ 2, 5, 8, 9 } },
                .{ "p WHERE a < d", &.{ 1, 2, 3, 4, 8, 9 } },
                .{ "p NOT INDEXED WHERE a > 1", &.{ 4, 5, 9 } },
                .{ "t WHERE s GLOB '5*'", &.{ 1, 5, 6 } },
                // Beside the rowid.
                .{ "p WHERE a > 1 AND id < 5", &.{4} },
                .{ "p WHERE a > 1 AND id BETWEEN 5 AND 9", &.{ 5, 9 } },
                .{ "p WHERE a > 1 AND id = 9", &.{9} },
                .{ "p WHERE a > 1 AND id IN (1, 4)", &.{4} },
                .{ "p WHERE a = 1 AND b > 'x' AND id > 2", &.{8} },
                // Rows that are older than the column.
                .{ "u WHERE later < 8", &.{ 1, 2, 3, 4, 5 } },
                .{ "u WHERE later > 7", &.{6} },
            }) |case| {
                const sql = try std.fmt.allocPrint(arena, "SELECT rowid, * FROM {s}", .{case[0]});
                try expectIds(arena, opened.db, case[1], sql);
                try unordered.append(arena, sql);
                for ([_][]const u8{ "", " DESC", " LIMIT 2", " DESC LIMIT 1 OFFSET 1" }) |end| try ordered.append(arena, try std.fmt.allocPrint(arena, "{s} ORDER BY rowid{s}", .{ sql, end }));
                for ([_][]const u8{ "min(rowid)", "max(rowid)", "count(*), sum(rowid)", "max(rowid), *", "DISTINCT count(*)" }) |result| try ordered.append(arena, try std.fmt.allocPrint(arena, "SELECT {s} FROM {s}", .{ result, case[0] }));
                try ordered.append(arena, try std.fmt.allocPrint(arena, "SELECT rowid, count(*) FROM {s} GROUP BY rowid ORDER BY rowid DESC", .{case[0]}));
            }
            try unordered.append(arena, "SELECT * FROM w WHERE n > 1");
            try unordered.append(arena, "SELECT * FROM w WHERE k BETWEEN 'b' AND 'c' AND n < 5");
            try unordered.append(arena, "SELECT p.id, t.id FROM p, t WHERE p.a > 1 AND t.n < 7");
            try unordered.append(arena, "SELECT p.id, t.id FROM p LEFT JOIN t ON t.n > p.a AND t.n < 7");
            try ordered.append(arena, "SELECT a, count(*) FROM p GROUP BY a HAVING a > 1");
            try testing.expect(try compare(arena, space, sqlite3, "ranges.db", opened.db, unordered.items, .any) > 200);
            try testing.expect(try compare(arena, space, sqlite3, "ranges.db", opened.db, ordered.items, .same) > 800);
        }
    }.run);
}

test "query: statements that need only the columns of an index have the answers of sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            try create(arena, space, sqlite3, "covered.db", indexed_tables ++ "\nDROP TABLE w;\n" ++ keyed_tables);
            var opened: Opened = undefined;
            try opened.init(space, "covered.db");
            defer opened.deinit();
            var unordered: std.ArrayList([]const u8) = .empty;
            var ordered: std.ArrayList([]const u8) = .empty;
            // A table with the columns that an index of it has, and the conditions to find the rows with.
            for ([_]struct { []const u8, []const []const u8, []const []const u8 }{
                .{ "t", &.{ "n", "id" }, &.{ "n = 5", "n IS NULL", "n IN (7, 'abc', x'35', 9007199254740993)", "n < 7", "n >= 7", "n > 0 AND id > 3", "n = 5 AND id BETWEEN 2 AND 7" } },
                .{ "t", &.{ "s", "id" }, &.{ "s = 5", "s IN ('5', x'35', 'nope')", "s > '5'", "s IS NULL", "s BETWEEN '0' AND 'b' AND id <> 3" } },
                .{ "t", &.{ "c", "id" }, &.{ "c = 'AB'", "c = 'ab' AND c > 'a' COLLATE BINARY", "c >= 'b'", "c < 'b'", "c IS NULL" } },
                .{ "t", &.{ "r", "id" }, &.{ "r = 2", "r = 0", "r > 1", "r >= 9007199254740992", "r IN (1, 1.5, 2)", "r IS NULL" } },
                .{ "t", &.{ "v", "id" }, &.{ "v = 5", "v IN (5, '5', x'35')", "v > 5", "v >= 9007199254740992", "v < 9e999", "v IS NULL" } },
                // Several columns in both directions, and a unique index with a row that is older than the column of another one.
                .{ "p", &.{ "d", "b", "a", "id" }, &.{ "a = 1", "a = 1 AND b > 'x'", "a IN (1, 2) AND b = 'y'", "a > 1", "a IS NULL AND d > 60", "a = 1 AND id > 2" } },
                .{ "u", &.{ "a", "b", "rowid" }, &.{ "b = 'x'", "b = 'x' AND a >= 1", "b > 'x'" } },
                .{ "u", &.{ "later", "rowid" }, &.{ "later = 7", "later > 7", "later IS NULL" } },
                // The first column has another collation than the table.
                .{ "odd", &.{ "b", "a", "id" }, &.{ "b = 'x' COLLATE nocase", "b = 'x' COLLATE nocase AND a = 1" } },
                // The items end with the primary key. That of `q` has a column twice.
                .{ "m", &.{ "n", "id" }, &.{ "n = 5", "n > 5", "n = 5 AND id > 4" } },
                .{ "m", &.{ "s", "n", "id" }, &.{ "s = 5", "s > '5' AND +n = 5", "s IS NULL" } },
                .{ "m", &.{ "c", "id" }, &.{ "c = 'AB'", "c = 'AB' COLLATE BINARY", "c >= 'b'" } },
                .{ "m", &.{ "r", "id" }, &.{ "r = 2", "r = 0", "r >= 9007199254740992" } },
                .{ "q", &.{ "c", "a", "b" }, &.{ "a = 2", "a IN (3, 1) AND c < 2", "b = 'x'", "b >= 'x ' AND b < 'z'" } },
            }) |case| for (case[2]) |condition| {
                const table = case[0];
                const column = case[1][0];
                const has_rowid = std.mem.findScalar(u8, "tpuo", table[0]) != null;
                const all = try std.mem.join(arena, ", ", case[1]);
                // Only this order leaves nothing open.
                const key = if (has_rowid) "rowid" else if (table[0] == 'm') "id" else "c, b COLLATE BINARY";
                for ([_]struct { []const u8, Order }{
                    .{ "SELECT {all}, typeof({x}), {x} / 4, {x} || '' FROM {t} WHERE {w}", .any },
                    .{ "SELECT {all} FROM {t} WHERE {w} ORDER BY {k} LIMIT 2 OFFSET 1", .same },
                    .{ "SELECT {all} FROM {t} WHERE {w} ORDER BY typeof({x}) DESC, {k}", .same },
                    .{ "SELECT count(*), count({x}), min(typeof({x})), sum(length({x})) FROM {t} WHERE {w}", .same },
                    .{ "SELECT typeof({x}), count(*) FROM {t} WHERE {w} GROUP BY 1 HAVING count({x}) < 3 ORDER BY 1", .same },
                    .{ "SELECT DISTINCT typeof({x}) FROM {t} WHERE {w}", .any },
                    .{ "SELECT abs(CASE WHEN typeof({x}) = 'text' THEN -9223372036854775807 - 1 ELSE 1 END) FROM {t} WHERE {w}", .any },
                    .{ "SELECT 1 FROM {t} WHERE {w}", .any },
                }) |form| {
                    var sql: []const u8 = form[0];
                    for ([_][]const u8{ "{all}", "{x}", "{t}", "{k}" }, [_][]const u8{ all, column, table, key }) |mark, text| sql = try std.mem.replaceOwned(u8, arena, sql, mark, text);
                    const without = try std.mem.replaceOwned(u8, arena, sql, "{w}", try std.fmt.allocPrint(arena, "(({s}) OR 0)", .{condition}));
                    sql = try std.mem.replaceOwned(u8, arena, sql, "{w}", condition);
                    errdefer std.debug.print("sql: {s}\n", .{sql});
                    const expected = try answer(arena, opened.db, without);
                    const outcome = try answer(arena, opened.db, sql);
                    // Each tree is one page. With a page of the table, there would be two.
                    if (outcome.refusal == null) try testing.expectEqual(1, try countPages(&opened, sql));
                    try testing.expectEqual(expected.refusal, outcome.refusal);
                    try testing.expectEqualDeep(expected.rows, outcome.rows);
                    try (if (form[1] == .same) &ordered else &unordered).append(arena, sql);
                }
            };
            for ([_][]const u8{ "max(id)", "min(id)", "max(id), n" }) |result| for ([_][]const u8{ "n = 5", "n > 0 AND id < 7" }) |condition| {
                const sql = try std.fmt.allocPrint(arena, "SELECT {s} FROM t WHERE {s}", .{ result, condition });
                try testing.expect(try countPages(&opened, sql) == 1);
                try ordered.append(arena, sql);
            };
            // One column that the index does not have is enough to need the table, wherever it is.
            for ([_][]const u8{
                "SELECT n, s FROM t WHERE n = 5",
                "SELECT n FROM t WHERE n = 5 AND s IS NOT NULL",
                "SELECT n FROM t WHERE n = 5 ORDER BY s",
                "SELECT count(s) FROM t WHERE n = 5",
                "SELECT count(*) FROM t WHERE n = 5 GROUP BY s",
                "SELECT count(*) FROM t WHERE n = 5 GROUP BY n HAVING max(s) > ''",
                "SELECT count(*) FROM t WHERE n = 5 ORDER BY sum(r)",
                "SELECT id, s FROM m WHERE n = 5",
            }) |sql| {
                errdefer std.debug.print("sql: {s}\n", .{sql});
                try testing.expectEqual(2, try countPages(&opened, sql));
                try unordered.append(arena, sql);
            }
            {
                var rows = try opened.db.query("SELECT r, typeof(r), r / 4 FROM t WHERE r = 2");
                defer rows.deinit();
                const row = (try rows.next()).?;
                try testing.expectEqual(2, row[0].real);
                try testing.expectEqualStrings("real", row[1].text.bytes);
                try testing.expectEqual(0.5, row[2].real);
            }
            // Older versions can give other answers to some of these.
            if (is_old) return;
            const unordered_count = try compare(arena, space, sqlite3, "covered.db", opened.db, unordered.items, .any);
            const ordered_count = try compare(arena, space, sqlite3, "covered.db", opened.db, ordered.items, .same);
            errdefer std.debug.print("rows: {d} and {d}\n", .{ unordered_count, ordered_count });
            try testing.expect(unordered_count > 400 and ordered_count > 300);
        }
    }.run);
}

/// Has 100 different values in `k`, and each value of `s` once.
const large_indexed_table =
    \\CREATE TABLE g(id INTEGER PRIMARY KEY, k INT, s TEXT, pad TEXT);
    \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 100000) INSERT INTO g SELECT i, i % 100, printf('%08d', i * 7919 % 100000), printf('%0100d', i) FROM n;
    \\CREATE INDEX gk ON g(k);
    \\CREATE INDEX gs ON g(s DESC);
;

test "query: a condition on an indexed column reads only the pages from the roots to the rows" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "large.db", large_indexed_table);
            var opened: Opened = undefined;
            try opened.init(space, "large.db");
            defer opened.deinit();
            const depth = depth: {
                var cursor = try (try opened.db.table("g")).cursor();
                defer cursor.deinit();
                try testing.expect(try cursor.first());
                const path = &cursor.tree.rows.path;
                var deepest = path.depth;
                for ((try opened.db.table("g")).entry.indexes) |index| {
                    var of_index: azito.index_cursor.IndexCursor = .init(path.pager, path.usable_size, index.root_page);
                    defer of_index.deinit();
                    try testing.expect(try of_index.first());
                    deepest = @max(deepest, of_index.path.depth);
                }
                break :depth deepest;
            };
            try testing.expect(depth >= 2 and depth <= 4);
            // To see that there are no more items, the next leaf can be needed.
            const both = 2 * depth + 1;
            for ([_]struct { []const u8, usize, usize }{
                // The most pages to read, and the rows.
                .{ "SELECT pad FROM g WHERE s = '00012345'", both, 1 },
                .{ "SELECT pad FROM g WHERE s IS '00012345' AND k > 1000", both, 0 },
                .{ "SELECT pad FROM g WHERE k >= 0 AND '00012345' = s ORDER BY pad", both, 1 },
                .{ "SELECT max(id), count(*) FROM g WHERE s = '00012345'", both, 1 },
                .{ "SELECT pad FROM g WHERE s = '00012345' AND k IN (1, 2, 3)", both, 0 },
                .{ "SELECT pad FROM g WHERE s = 'nope'", depth + 1, 0 },
                .{ "SELECT pad FROM g WHERE s IS NULL", depth + 1, 0 },
                .{ "SELECT pad FROM g WHERE s IN ('00012345', '00099999', '00000001', '00012345')", 3 * both, 3 },
                // The rows are on 1000 of more than 2500 pages.
                .{ "SELECT pad FROM g WHERE k = 5", 1100, 1000 },
                .{ "SELECT pad FROM g WHERE k = 5 ORDER BY id DESC LIMIT 3", 20, 3 },
                .{ "SELECT max(id) FROM g WHERE k = 5", 20, 1 },
                // The index has all that is needed. The 1000 items are on a few pages.
                .{ "SELECT sum(id) FROM g WHERE k = 42", depth + 5, 1 },
                .{ "SELECT id, k, rowid FROM g WHERE k = 42 AND id > 50000 ORDER BY k, id DESC", depth + 5, 500 },
                .{ "SELECT k, count(*), max(id) FROM g WHERE k IN (42, 7) GROUP BY k HAVING min(id) > 1", 2 * (depth + 5), 2 },
                .{ "SELECT DISTINCT typeof(k) FROM g WHERE k = 42", depth + 5, 1 },
                .{ "SELECT s, id FROM g WHERE s = '00012345'", depth + 1, 1 },
                // With a rowid, the index is not needed.
                .{ "SELECT pad FROM g WHERE id = 5 AND k = 5", depth, 1 },
                .{ "SELECT pad FROM g WHERE id IN (5, 105) AND k = 5", 2 * depth, 2 },
            }) |case| {
                errdefer std.debug.print("sql: {s}\n", .{case[0]});
                const pages = try countPages(&opened, case[0]);
                errdefer std.debug.print("depth {d}: {d} pages\n", .{ depth, pages });
                try testing.expect(pages <= case[1]);
                const is_ordered = std.mem.find(u8, case[0], "ORDER BY") != null;
                try testing.expectEqual(case[2], try compare(arena, space, sqlite3, "large.db", opened.db, &.{case[0]}, if (is_ordered) .same else .any));
            }
            for ([_][]const u8{
                "SELECT pad FROM g NOT INDEXED WHERE s = '00012345'",
                "SELECT pad FROM g WHERE +s = '00012345'",
                "SELECT pad FROM g WHERE s = '00012345' COLLATE nocase",
                "SELECT pad FROM g WHERE s = CAST(12345 AS INT)",
                "SELECT pad FROM g WHERE s = '00012345' OR s = 'nope'",
                "SELECT pad FROM g WHERE s LIKE '00012345'",
                // An index that has all that is needed is not read if it does not help to find the rows.
                "SELECT s FROM g NOT INDEXED WHERE s = '00012345'",
                "SELECT s FROM g WHERE +s = '00012345'",
                "SELECT s FROM g WHERE s = '00012345' OR s = 'nope'",
                "SELECT s FROM g WHERE s LIKE '00012345'",
            }) |sql| {
                errdefer std.debug.print("sql: {s}\n", .{sql});
                try testing.expect(try countPages(&opened, sql) > 2000);
                try testing.expectEqual(1, try compare(arena, space, sqlite3, "large.db", opened.db, &.{sql}, .any));
            }
        }
    }.run);
}

test "query: a range of an indexed column reads only the pages from the roots to the rows" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "large-ranges.db", large_indexed_table ++ "\nCREATE INDEX gks ON g(k, s DESC);");
            var opened: Opened = undefined;
            try opened.init(space, "large-ranges.db");
            defer opened.deinit();
            // All trees have 3 levels or fewer. Each row can be below another interior page, and for the last item, the next leaf can be needed.
            const depth = 3;
            for ([_]struct { []const u8, usize, usize }{
                // The most pages to read, and the rows.
                .{ "SELECT pad FROM g WHERE s > '00099990'", (depth + 1) + 1 + 9 * (depth - 1), 9 },
                .{ "SELECT pad FROM g WHERE s >= '00099990' AND s < '00099992' AND s <> 'x'", (depth + 1) + 1 + 2 * (depth - 1), 2 },
                .{ "SELECT pad FROM g WHERE s < '00000003' ORDER BY s", (depth + 1) + 1 + 3 * (depth - 1), 3 },
                .{ "SELECT pad FROM g WHERE s BETWEEN '00050000' AND '00050004'", (depth + 1) + 1 + 5 * (depth - 1), 5 },
                .{ "SELECT pad FROM g WHERE s > '0' AND s > '00099997'", (depth + 1) + 1 + 2 * (depth - 1), 2 },
                .{ "SELECT max(id), count(*) FROM g WHERE s > '00099990'", (depth + 1) + 1 + 9 * (depth - 1), 1 },
                .{ "SELECT pad FROM g WHERE s > '00099999'", depth + 1, 0 },
                .{ "SELECT pad FROM g WHERE s > NULL", 1, 0 },
                .{ "SELECT pad FROM g WHERE k < 0", 2 * (depth + 1), 0 },
                .{ "SELECT pad FROM g WHERE k = 7 AND s > '00099500'", (depth + 1) + 1 + 5 * (depth - 1), 5 },
                .{ "SELECT pad FROM g WHERE k IN (7, 8) AND s > '00099500'", 2 * (depth + 1) + 1 + 10 * (depth - 1), 10 },
                .{ "SELECT pad FROM g WHERE k = 7 AND s > '00099500' AND id > 0", (depth + 1) + 1 + 5 * (depth - 1), 5 },
                // The index has all that is needed. Of two that are as good for the condition, only one does.
                .{ "SELECT id, s FROM g WHERE s > '00099990'", (depth + 1) + 1, 9 },
                .{ "SELECT max(s), min(s), count(*) FROM g WHERE k = 7", 2 * depth + 10, 1 },
                .{ "SELECT id, k FROM g WHERE k = 7 AND s > '00099500' ORDER BY s", (depth + 1) + 1, 5 },
                // The rowid comes first.
                .{ "SELECT pad FROM g WHERE id = 5 AND s > '0'", depth, 1 },
                .{ "SELECT pad FROM g WHERE id <= 20 AND s > '0'", depth, 20 },
            }) |case| {
                errdefer std.debug.print("sql: {s}\n", .{case[0]});
                const pages = try countPages(&opened, case[0]);
                errdefer std.debug.print("{d} pages\n", .{pages});
                try testing.expect(pages <= case[1]);
                const is_ordered = std.mem.find(u8, case[0], "ORDER BY") != null;
                try testing.expectEqual(case[2], try compare(arena, space, sqlite3, "large-ranges.db", opened.db, &.{case[0]}, if (is_ordered) .same else .any));
            }
            for ([_][]const u8{
                "SELECT pad FROM g NOT INDEXED WHERE s > '00099990'",
                "SELECT pad FROM g WHERE +s > '00099990'",
                "SELECT pad FROM g WHERE s > '00099990' COLLATE nocase",
                "SELECT pad FROM g WHERE s > '00099990' OR s = 'nope'",
                "SELECT pad FROM g WHERE s GLOB '0009999[1-9]'",
                "SELECT pad FROM g WHERE s > '00099990' AND id > 0",
            }) |sql| {
                errdefer std.debug.print("sql: {s}\n", .{sql});
                try testing.expect(try countPages(&opened, sql) > 2000);
                try testing.expectEqual(9, try compare(arena, space, sqlite3, "large-ranges.db", opened.db, &.{sql}, .any));
            }
            // If a range has about as many items as the file has pages, the search ends after a few pages of the index, and the table is read as without it.
            const all_pages = try countPages(&opened, "SELECT count(pad) FROM g NOT INDEXED WHERE k > 5");
            const pages = try countPages(&opened, "SELECT count(pad) FROM g WHERE k > 5");
            errdefer std.debug.print("{d} pages, and {d} without the index\n", .{ pages, all_pages });
            try testing.expect(pages <= all_pages + all_pages / 50);
            _ = try compare(arena, space, sqlite3, "large-ranges.db", opened.db, &.{"SELECT count(pad) FROM g WHERE k > 5"}, .same);
        }
    }.run);
}

test "query: a range of an index is never the reason to refuse a statement" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            // The index of `deep` has more levels than the table, because only a few of its items fit on an interior page.
            try create(arena, space, sqlite3, "kept-range.db",
                \\PRAGMA page_size = 512;
                \\CREATE TABLE g(id INTEGER PRIMARY KEY, k INT, s TEXT);
                \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 2000) INSERT INTO g SELECT i, i % 100, printf('%08d', i) FROM n;
                \\CREATE INDEX gk ON g(k);
                \\CREATE TABLE deep(id INTEGER PRIMARY KEY, a TEXT);
                \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 200) INSERT INTO deep SELECT i, printf('%090d', i % 7) FROM n;
                \\CREATE INDEX da ON deep(a);
            );
            var opened: Opened = undefined;
            try opened.init(space, "kept-range.db");
            defer opened.deinit();

            // The rows that an index leaves out add nothing to what a statement can hold. Each of these holds more than the others add.
            var retried: usize = 0;
            for ([_][]const u8{
                "SELECT id, {long} || s FROM g WHERE k > 98 ORDER BY s",
                "SELECT id, {long} || s FROM g WHERE k < 1 ORDER BY s DESC LIMIT 12 OFFSET 3",
                "SELECT DISTINCT {long} || s FROM g WHERE k BETWEEN 5 AND 5 LIMIT 15 OFFSET 2",
                "SELECT group_concat({long} || s) FROM g WHERE k > 98",
                "SELECT id, max({long} || s) FROM g WHERE k > 98 GROUP BY id",
            }) |form| {
                const sql = try std.mem.replaceOwned(u8, arena, form, "{long}", "'" ++ @as([4000]u8, @splat('y')) ++ "'");
                errdefer std.debug.print("sql: {s}\n", .{sql});
                const without = try std.mem.replaceOwned(u8, arena, sql, " g WHERE", " g NOT INDEXED WHERE");
                const all_pages = try countPages(&opened, without);
                try testing.expect(try countPages(&opened, sql) < all_pages);
                for ([_]usize{ 1024, 16 * 1024, 48 * 1024, 64 * 1024, 1024 * 1024 }) |max_held| {
                    errdefer std.debug.print("max_held: {d}\n", .{max_held});
                    var steady = steadyAllocator();
                    const db: *azito.Database = try .open(steady.allocator(), opened.file, .{ .max_held = max_held });
                    defer db.close();
                    const expected = try answer(arena, db, without);
                    const outcome = try answer(arena, db, sql);
                    try testing.expectEqual(expected.refusal, outcome.refusal);
                    try testing.expectEqualDeep(expected.rows, outcome.rows);
                    if (outcome.refusal == null) retried += @intFromBool(try countPagesOf(&opened, sql, .{ .max_held = max_held }) > all_pages);
                }
                _ = try compare(arena, space, sqlite3, "kept-range.db", opened.db, &.{sql}, .any);
            }
            errdefer std.debug.print("retried: {d}\n", .{retried});
            try testing.expect(retried > 2);

            // The cache has room for the table, but at first not for the index.
            const sql = "SELECT id FROM deep WHERE a > '" ++ @as([89]u8, @splat('0')) ++ "5'";
            const without = "SELECT id FROM deep NOT INDEXED WHERE a > '" ++ @as([89]u8, @splat('0')) ++ "5'";
            var seen_full = false;
            var seen_indexed = false;
            for (1..12) |cache_pages| {
                errdefer std.debug.print("cache: {d}\n", .{cache_pages});
                const db: *azito.Database = try .open(testing.allocator, opened.file, .{ .cache_pages = cache_pages });
                defer db.close();
                const expected = try answer(arena, db, without);
                const outcome = try answer(arena, db, sql);
                try testing.expectEqual(expected.refusal, outcome.refusal);
                try testing.expectEqualDeep(expected.rows, outcome.rows);
                if (expected.refusal != null) continue;
                try testing.expectEqual(28, outcome.rows.len);
                const path: azito.index_cursor.IndexCursor = path: {
                    var cursor = try (try db.table("deep")).cursor();
                    defer cursor.deinit();
                    const of_table = &cursor.tree.rows.path;
                    break :path .init(of_table.pager, of_table.usable_size, (try db.table("deep")).entry.indexes[0].root_page);
                };
                var of_index = path;
                defer of_index.deinit();
                if (of_index.first()) |_| {
                    seen_indexed = true;
                } else |err| {
                    try testing.expectEqual(error.CacheFull, err);
                    seen_full = true;
                }
            }
            try testing.expect(seen_full and seen_indexed);
        }
    }.run);
}

test "query: a limit of a range is refused only if a row needs it" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "limits.db", indexed_tables);
            var opened: Opened = undefined;
            try opened.init(space, "limits.db");
            defer opened.deinit();
            for ([_]struct { []const u8, []const i64, ?Error }{
                .{ "a > {F}", &.{}, error.IntegerOverflow },
                .{ "a BETWEEN 1 AND {F}", &.{}, error.IntegerOverflow },
                .{ "a BETWEEN {F} AND 1", &.{}, error.IntegerOverflow },
                .{ "a = 1 AND b < {F}", &.{}, error.IntegerOverflow },
                .{ "a > 1 AND a < {F}", &.{}, error.IntegerOverflow },
                // No row gets to the value.
                .{ "a BETWEEN 9 AND {F}", &.{}, null },
                .{ "a > 9 AND a < {F}", &.{}, null },
                .{ "a BETWEEN NULL AND {F}", &.{}, null },
                .{ "a = 9 AND b < {F}", &.{}, null },
                .{ "a > NULL AND a > {F}", &.{}, null },
            }) |case| {
                const condition = try std.mem.replaceOwned(u8, arena, case[0], "{F}", limit_failing);
                errdefer std.debug.print("WHERE {s}\n", .{condition});
                for ([_][]const u8{ "p", "p NOT INDEXED" }) |table| {
                    const outcome = try answer(arena, opened.db, try std.fmt.allocPrint(arena, "SELECT id FROM {s} WHERE {s}", .{ table, condition }));
                    try testing.expectEqual(case[2], outcome.refusal);
                    try testing.expectEqual(case[1].len, outcome.rows.len);
                }
                // With an index, sqlite3 computes the value before the first row, and refuses it even if no row needs it.
                if (case[2] != null) _ = try compare(arena, space, sqlite3, "limits.db", opened.db, &.{try std.fmt.allocPrint(arena, "SELECT id FROM p WHERE {s}", .{condition})}, .any);
            }
            // The other conditions are not computed for the rows that are left out.
            const at_four = "abs(CASE WHEN id = 4 THEN -9223372036854775807 - 1 ELSE id END) > 0";
            for ([_]struct { []const u8, []const i64, ?Error }{
                .{ at_four ++ " AND a < 2 ORDER BY id", &.{ 1, 2, 3, 8 }, null },
                .{ at_four ++ " AND +a < 2 ORDER BY id", &.{ 1, 2, 3 }, error.IntegerOverflow },
                .{ at_four ++ " AND a >= 2 ORDER BY id", &.{}, error.IntegerOverflow },
            }) |case| {
                const outcome = try answer(arena, opened.db, try std.fmt.allocPrint(arena, "SELECT id FROM p WHERE {s}", .{case[0]}));
                errdefer std.debug.print("WHERE {s}\n", .{case[0]});
                try testing.expectEqual(case[2], outcome.refusal);
                try testing.expectEqual(case[1].len, outcome.rows.len);
                for (case[1], outcome.rows) |id, row| try testing.expectEqual(id, row[0].integer);
            }
        }
    }.run);
}

test "query: an index is never the reason to refuse a statement" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            // The index of `deep` has more levels than the table, because only a few of its items fit on an interior page.
            try create(arena, space, sqlite3, "kept-index.db",
                \\PRAGMA page_size = 512;
                \\CREATE TABLE g(id INTEGER PRIMARY KEY, k INT, s TEXT);
                \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 2000) INSERT INTO g SELECT i, i % 100, printf('%08d', i) FROM n;
                \\CREATE INDEX gk ON g(k);
                \\CREATE TABLE deep(id INTEGER PRIMARY KEY, a TEXT);
                \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 200) INSERT INTO deep SELECT i, printf('%090d', i % 7) FROM n;
                \\CREATE INDEX da ON deep(a);
            );
            var opened: Opened = undefined;
            try opened.init(space, "kept-index.db");
            defer opened.deinit();

            // The rows that an index leaves out add nothing to what a statement can hold. Each of these holds more than the others add.
            var retried: usize = 0;
            for ([_][]const u8{
                "SELECT id, {long} || s FROM g WHERE k = 5 ORDER BY s",
                "SELECT id, {long} || s FROM g WHERE k = 5 ORDER BY s DESC LIMIT 12 OFFSET 3",
                "SELECT DISTINCT id, {long} || s FROM g WHERE k = 5",
                "SELECT DISTINCT {long} || s FROM g WHERE k = 5 LIMIT 15 OFFSET 2",
                "SELECT group_concat({long} || s) FROM g WHERE k = 5",
                "SELECT id, max({long} || s) FROM g WHERE k = 5 GROUP BY s ORDER BY s",
                "SELECT id, max({long} || s) FROM g WHERE k = 5 GROUP BY id",
                "SELECT s FROM g WHERE k = 5 AND {long} || s > 'x'",
                // The index has all that is needed.
                "SELECT id, {long} || id FROM g WHERE k = 5 ORDER BY k, id DESC",
                "SELECT DISTINCT {long} || id FROM g WHERE k = 5 LIMIT 15 OFFSET 2",
                "SELECT group_concat({long} || id) FROM g WHERE k = 5",
            }) |form| {
                const sql = try std.mem.replaceOwned(u8, arena, form, "{long}", "'" ++ @as([4000]u8, @splat('y')) ++ "'");
                errdefer std.debug.print("sql: {s}\n", .{sql});
                for ([_]usize{ 1024, 16 * 1024, 48 * 1024, 64 * 1024, 1024 * 1024 }) |max_held| {
                    errdefer std.debug.print("max_held: {d}\n", .{max_held});
                    var steady = steadyAllocator();
                    const db: *azito.Database = try .open(steady.allocator(), opened.file, .{ .max_held = max_held });
                    defer db.close();
                    const without = try std.mem.replaceOwned(u8, arena, sql, " g WHERE", " g NOT INDEXED WHERE");
                    const expected = try answer(arena, db, without);
                    const outcome = try answer(arena, db, sql);
                    try testing.expectEqual(expected.refusal, outcome.refusal);
                    try testing.expectEqualDeep(expected.rows, outcome.rows);
                    if (outcome.refusal) |err| try testing.expectEqual(error.TooBig, err) else try testing.expect(outcome.rows.len > 0);
                    // Only with what the other rows add, there is room for so much. So the whole table was read after all.
                    if (outcome.refusal == null) {
                        const all_pages = try countPages(&opened, without);
                        try testing.expect(try countPages(&opened, sql) < all_pages);
                        retried += @intFromBool(try countPagesOf(&opened, sql, .{ .max_held = max_held }) > all_pages);
                    }
                }
                _ = try compare(arena, space, sqlite3, "kept-index.db", opened.db, &.{sql}, .any);
            }
            errdefer std.debug.print("retried: {d}\n", .{retried});
            try testing.expect(retried > 5);

            // The cache has room for the table, but not for the index.
            const table_depth = depth: {
                var cursor = try (try opened.db.table("deep")).cursor();
                defer cursor.deinit();
                try testing.expect(try cursor.first());
                break :depth cursor.tree.rows.path.depth;
            };
            const sql = "SELECT id FROM deep WHERE a = '" ++ @as([89]u8, @splat('0')) ++ "3'";
            var ids: [29]i64 = undefined;
            for (&ids, 0..) |*id, i| id.* = @intCast(3 + 7 * i);
            for (table_depth..table_depth + 6) |cache_pages| {
                errdefer std.debug.print("cache: {d}\n", .{cache_pages});
                const db: *azito.Database = try .open(testing.allocator, opened.file, .{ .cache_pages = cache_pages });
                defer db.close();
                try expectIds(arena, db, &ids, sql);
            }
            {
                const db: *azito.Database = try .open(testing.allocator, opened.file, .{ .cache_pages = table_depth });
                defer db.close();
                var cursor = try (try db.table("deep")).cursor();
                defer cursor.deinit();
                const path = &cursor.tree.rows.path;
                var of_index: azito.index_cursor.IndexCursor = .init(path.pager, path.usable_size, (try db.table("deep")).entry.indexes[0].root_page);
                defer of_index.deinit();
                try testing.expectError(error.CacheFull, of_index.first());
            }
        }
    }.run);
}

test "query: a value that an index would be searched for is refused only if a row needs it" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions compute some parts at other times.
            if (is_old) return;
            try create(arena, space, sqlite3, "indexed.db", indexed_tables);
            var opened: Opened = undefined;
            try opened.init(space, "indexed.db");
            defer opened.deinit();
            const failing = limit_failing;
            const at_four = "abs(CASE WHEN id = 4 THEN -9223372036854775807 - 1 ELSE id END) > 0";
            for ([_]struct { []const u8, []const i64, ?Error }{
                .{ "p WHERE a = " ++ failing, &.{}, error.IntegerOverflow },
                .{ "p WHERE a IN (1, 2, " ++ failing ++ ")", &.{}, error.IntegerOverflow },
                .{ "p WHERE b = " ++ failing ++ " AND a = 9", &.{}, error.IntegerOverflow },
                .{ "p WHERE b = " ++ failing ++ " AND a = NULL", &.{}, error.IntegerOverflow },
                .{ "p WHERE a = NULL AND b = " ++ failing, &.{}, null },
                .{ "p WHERE a = 1 AND b = " ++ failing, &.{}, error.IntegerOverflow },
                // The other conditions are not computed for the rows that are left out.
                .{ "p WHERE " ++ at_four ++ " AND a = 1 ORDER BY id", &.{ 1, 2, 3, 8 }, null },
                .{ "p WHERE " ++ at_four ++ " AND a = 1 ORDER BY id DESC", &.{ 8, 3, 2, 1 }, null },
                .{ "p WHERE " ++ at_four ++ " AND +a = 1 ORDER BY id", &.{ 1, 2, 3 }, error.IntegerOverflow },
                .{ "p WHERE " ++ at_four ++ " AND a = 2 ORDER BY id", &.{}, error.IntegerOverflow },
            }) |case| {
                const sql = try std.fmt.allocPrint(arena, "SELECT id FROM {s}", .{case[0]});
                errdefer std.debug.print("sql: {s}\n", .{sql});
                var log: Io.Writer.Allocating = .init(arena);
                errdefer std.debug.print("{s}", .{log.written()});
                const outcome = try answer(arena, opened.db, sql);
                try testing.expectEqual(case[2], outcome.refusal);
                try testing.expectEqual(case[1].len, outcome.rows.len);
                for (case[1], outcome.rows) |id, row| try testing.expectEqual(id, row[0].integer);
                // In `a = NULL`, sqlite3 knows the answer before it computes anything.
                if (std.mem.find(u8, sql, "= NULL") != null) continue;
                const expected = try statements.run(arena, space, sqlite3, "indexed.db", &.{.{ .sql = sql, .columns = 1 }}, &log.writer);
                try testing.expectEqualDeep(expected[0].rows, outcome.rows);
                if (outcome.refusal) |err| try expectReason(err, expected[0].refusal) else try testing.expectEqual(null, expected[0].refusal);
            }
        }
    }.run);
}

test "query: an item of an index without a row is corrupt" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            // The index of `t` is changed into that of `other`, which has the rows 3, 4, and 7 too.
            try create(arena, space, sqlite3, "missing.db", schema_tests.allow_schema_changes ++
                \\CREATE TABLE t(id INTEGER PRIMARY KEY, a, b);
                \\INSERT INTO t(id, a) VALUES (1, 'x'), (2, 'x'), (5, 'x'), (6, 'z');
                \\CREATE INDEX ta ON t(a);
                \\CREATE TABLE other(id INTEGER PRIMARY KEY, a);
                \\INSERT INTO other VALUES (1, 'x'), (2, 'x'), (3, 'x'), (4, 'y'), (5, 'x'), (6, 'z'), (7, 'after');
                \\CREATE INDEX oa ON other(a);
                \\UPDATE sqlite_schema SET rootpage = (SELECT rootpage FROM sqlite_schema WHERE name = 'oa') WHERE name = 'ta';
            );
            var opened: Opened = undefined;
            try opened.init(space, "missing.db");
            defer opened.deinit();
            for ([_]struct { []const u8, []const i64, ?Error }{
                .{ "a = 'z'", &.{6}, null },
                .{ "a = 'nope'", &.{}, null },
                // Between two rows, between rows with other values, and after the last one.
                .{ "a = 'x'", &.{ 1, 2 }, error.Corrupt },
                .{ "a = 'x' ORDER BY id DESC", &.{5}, error.Corrupt },
                .{ "a = 'y'", &.{}, error.Corrupt },
                .{ "a = 'after'", &.{}, error.Corrupt },
                .{ "a = 'after' ORDER BY id DESC", &.{}, error.Corrupt },
                .{ "a IN ('y', 'z') ORDER BY id DESC", &.{6}, error.Corrupt },
                // The row is not needed, or the index is not used.
                .{ "a = 'x' LIMIT 2", &.{ 1, 2 }, null },
                .{ "a = 'x' AND id > 3", &.{5}, null },
                .{ "+a = 'x'", &.{ 1, 2, 5 }, null },
            }) |case| {
                const sql = try std.fmt.allocPrint(arena, "SELECT id, b FROM t WHERE {s}", .{case[0]});
                errdefer std.debug.print("sql: {s}\n", .{sql});
                const outcome = try answer(arena, opened.db, sql);
                try testing.expectEqual(case[2], outcome.refusal);
                try testing.expectEqual(case[1].len, outcome.rows.len);
                for (case[1], outcome.rows) |id, row| try testing.expectEqual(id, row[0].integer);
            }
            try testing.expectEqual(error.Corrupt, (try answer(arena, opened.db, "SELECT count(b) FROM t WHERE a = 'x'")).refusal.?);
            // If the table is not needed, sqlite3 does not notice this either.
            try expectIds(arena, opened.db, &.{ 1, 2, 3, 5 }, "SELECT id, a FROM t WHERE a = 'x'");
            try expectIds(arena, opened.db, &.{4}, "SELECT count(*) FROM t WHERE a = 'x'");
            try testing.expectEqual(5, try compare(arena, space, sqlite3, "missing.db", opened.db, &.{ "SELECT id, a FROM t WHERE a = 'x'", "SELECT count(*) FROM t WHERE a = 'x'" }, .any));
        }
    }.run);
}

const keyed_tables =
    \\CREATE TABLE w(a TEXT COLLATE NOCASE, b INT, x, PRIMARY KEY(a, b DESC)) WITHOUT ROWID;
    \\INSERT INTO w VALUES ('a', 1, 'p'), ('B', 1, 'q'), ('b', 2, 'r'), ('c', 'z', 's'), ('C', 3, 't');
    \\CREATE TABLE w2(a TEXT, x, PRIMARY KEY(a COLLATE NOCASE)) WITHOUT ROWID;
    \\INSERT INTO w2 VALUES ('a', 1), ('B', 2), ('c', 3), ('D', 4);
    \\CREATE TABLE m(id INT PRIMARY KEY, n INT, s TEXT, c TEXT COLLATE NOCASE, r REAL, UNIQUE(s, n DESC)) WITHOUT ROWID;
    \\INSERT INTO m VALUES (1, 5, '5', 'Ab', 1.0), (2.5, NULL, NULL, NULL, NULL), ('3x', 'abc', 'abc', 'AB', 1.5), (4, 7, '05', 'b', 9007199254740992.0);
    \\INSERT INTO m VALUES (x'35', 5, '5.0', 'ab', 2), (-6, x'35', x'35', 'B ', -0.0), (7, 9007199254740993, '7', '', '1e400'), (9007199254740993, 6, '5', 'a', NULL);
    \\ALTER TABLE m ADD COLUMN later INT DEFAULT 7;
    \\INSERT INTO m VALUES (10, 5, 'x', 'c', 3, 8), (11, 5, 'y', 'C', 3, NULL);
    \\CREATE INDEX mn ON m(n);
    \\CREATE INDEX mc ON m(c DESC, id);
    \\CREATE INDEX mcb ON m(c COLLATE BINARY);
    \\CREATE INDEX mr ON m(r);
    \\CREATE INDEX ml ON m(later);
    \\CREATE INDEX mp ON m(s) WHERE n = 5;
    \\CREATE INDEX me ON m(length(c));
    \\CREATE TABLE q(a INT, b TEXT, c REAL, d, PRIMARY KEY(c DESC, b COLLATE RTRIM, b)) WITHOUT ROWID;
    \\INSERT INTO q VALUES (1, 'x', 1, 1), (2, 'x ', 1, 2), (3, 'X', 1, 3), (1, 'y', 2.5, 4), (2, 'x', 2.5, 5), (3, 'x', -1e300, 6), (1, 'z', 'text', 7), (2, 'z ', 3, 8);
    \\CREATE INDEX qa ON q(a, c);
    \\CREATE INDEX qb ON q(b DESC, a);
;

test "query: conditions on the primary key or an index of a WITHOUT ROWID table have the answers of sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            try create(arena, space, sqlite3, "keyed.db", keyed_tables);
            var opened: Opened = undefined;
            try opened.init(space, "keyed.db");
            defer opened.deinit();
            var unordered: std.ArrayList([]const u8) = .empty;
            var ordered: std.ArrayList([]const u8) = .empty;
            for ([_]struct { []const u8, usize }{
                // The collation of the key is that of the column, or another one.
                .{ "w WHERE a = 'b' AND b > 1", 1 },
                .{ "w WHERE a = 'c' AND b > 3", 1 },
                .{ "w WHERE a = 'B'", 2 },
                .{ "w WHERE a = 'B' COLLATE BINARY", 1 },
                .{ "w WHERE a IN ('C', 'A') AND b <= 3", 2 },
                .{ "w WHERE a > 'A' AND b = 1", 1 },
                .{ "w WHERE a BETWEEN 'b' AND 'C'", 4 },
                .{ "w WHERE a = 'c' AND b IN (3, 'z', 4)", 2 },
                .{ "w WHERE a = 'c' AND b >= 3 AND b < 'z'", 1 },
                .{ "w WHERE a = 'a' OR b = 2", 2 },
                .{ "w WHERE a LIKE 'b'", 2 },
                .{ "w NOT INDEXED WHERE a = 'b' AND b = '2'", 1 },
                .{ "w WHERE b = 1", 2 },
                .{ "w2 WHERE a = 'b'", 0 },
                .{ "w2 WHERE a > 'a'", 1 },
                .{ "w2 WHERE a = 'b' COLLATE NOCASE", 1 },
                .{ "w2 WHERE a > 'a' COLLATE NOCASE", 3 },
                .{ "w2 WHERE a IN ('B', 'D', 'd')", 2 },
                .{ "w2 WHERE a COLLATE NOCASE BETWEEN 'A' AND 'b'", 2 },
                // The value is converted as by the column, but the column is not.
                .{ "m WHERE id = '1'", 1 },
                .{ "m WHERE id = ' 4.0 '", 1 },
                .{ "m WHERE id = 2.5", 1 },
                .{ "m WHERE id = '3x'", 1 },
                .{ "m WHERE id = x'35'", 1 },
                .{ "m WHERE id = 9007199254740992.0", 0 },
                .{ "m WHERE id > 9007199254740992.0", 3 },
                .{ "m WHERE id = CAST(1 AS TEXT)", 1 },
                .{ "m WHERE id IN (4, 1, 4.0, NULL, '7', 'nope')", 3 },
                .{ "m WHERE id IS NULL", 0 },
                .{ "m WHERE id = NULL", 0 },
                .{ "m WHERE id < ?", 0 },
                .{ "m WHERE id < 4", 3 },
                .{ "m WHERE 4 <= id AND id < 'a'", 6 },
                .{ "m WHERE id BETWEEN 1 AND 7 AND n = 5", 1 },
                // An index, whose items have the key before or after the other values.
                .{ "m WHERE n = 5", 4 },
                .{ "m WHERE n = '5' AND id > 4", 3 },
                .{ "m WHERE n IS NULL", 1 },
                .{ "m WHERE n > 5", 5 },
                .{ "m WHERE n IN (7, 'abc', x'35')", 3 },
                .{ "m WHERE s = 5", 2 },
                .{ "m WHERE s = 5 AND n = 5", 1 },
                .{ "m WHERE s = CAST(5 AS INT)", 4 },
                .{ "m WHERE c = 'AB'", 3 },
                .{ "m WHERE c = 'AB' COLLATE BINARY", 1 },
                .{ "m WHERE c = 'ab' AND id = '3x'", 1 },
                .{ "m WHERE c = 'ab' AND id > 1", 2 },
                .{ "m WHERE c >= 'b'", 4 },
                .{ "m WHERE c COLLATE RTRIM = 'B'", 1 },
                .{ "m WHERE r = 0", 1 },
                .{ "m WHERE r >= 9007199254740992", 2 },
                .{ "m WHERE later = 7", 8 },
                .{ "m WHERE later IS NULL", 1 },
                .{ "m NOT INDEXED WHERE n = 5 AND id < 10", 1 },
                .{ "m WHERE length(c) = 1", 4 },
                .{ "m WHERE s > '5' AND n = 5", 3 },
                // The same column is twice in the key, and the index has one of the two in another place.
                .{ "q WHERE c = 1", 3 },
                .{ "q WHERE c = 1 AND b = 'x'", 1 },
                .{ "q WHERE c = 1 AND b = 'x' COLLATE RTRIM", 2 },
                .{ "q WHERE c >= 1 AND c < 3", 5 },
                .{ "q WHERE c = 'text'", 1 },
                .{ "q WHERE c > 2.5", 2 },
                .{ "q WHERE c IN (2.5, -1e300, 1) AND b COLLATE RTRIM = 'x'", 4 },
                .{ "q WHERE a = 2", 3 },
                .{ "q WHERE a = 2 AND c > 1", 2 },
                .{ "q WHERE a IN (3, 1) AND c < 2", 3 },
                .{ "q WHERE b = 'x'", 3 },
                .{ "q WHERE b >= 'x ' AND b < 'z'", 2 },
                .{ "q WHERE b = 'x' AND a = 2", 1 },
            }) |case| {
                const sql = try std.fmt.allocPrint(arena, "SELECT * FROM {s}", .{case[0]});
                errdefer std.debug.print("sql: {s}\n", .{sql});
                const outcome = try answer(arena, opened.db, sql);
                try testing.expectEqual(null, outcome.refusal);
                try testing.expectEqual(case[1], outcome.rows.len);
                // No index helps below an `OR`. The rows come in the same order without it.
                const where = std.mem.find(u8, sql, " WHERE ").? + " WHERE ".len;
                const expected = try answer(arena, opened.db, try std.fmt.allocPrint(arena, "{s}(({s}) OR 0)", .{ sql[0..where], sql[where..] }));
                try testing.expectEqualDeep(expected.rows, outcome.rows);
                try unordered.append(arena, sql);
                const key = switch (case[0][0]) {
                    'w' => "a COLLATE BINARY, {s} COLLATE BINARY",
                    'm' => "{s}, id",
                    else => "{s} COLLATE BINARY DESC, c, b COLLATE BINARY",
                };
                const other = if (std.mem.startsWith(u8, case[0], "w2")) "x" else if (case[0][0] == 'q') "a" else if (case[0][0] == 'm') "n" else "b";
                const by = try std.mem.replaceOwned(u8, arena, key, "{s}", other);
                for ([_][]const u8{ "", " LIMIT 2", " LIMIT 1 OFFSET 1" }) |end| try ordered.append(arena, try std.fmt.allocPrint(arena, "{s} ORDER BY {s}{s}", .{ sql, by, end }));
                try ordered.append(arena, try std.fmt.allocPrint(arena, "SELECT count(*), count({s}), sum(length({s})) FROM {s}", .{ other, other, case[0] }));
                try ordered.append(arena, try std.fmt.allocPrint(arena, "SELECT typeof({s}), count(*) FROM {s} GROUP BY 1 ORDER BY 1", .{ other, case[0] }));
            }
            // Conditions of a join are not looked for in the key or an index, but the answers are the same.
            try unordered.append(arena, "SELECT * FROM w, w2 WHERE w.a = 'b' AND w2.a = 'c'");
            try unordered.append(arena, "SELECT * FROM w LEFT JOIN m ON m.id = w.b WHERE w.a > 'a'");
            try ordered.append(arena, "SELECT a, count(*) FROM q GROUP BY a HAVING a = 1");
            // Older versions can give other answers to some of these.
            if (is_old) return;
            const unordered_count = try compare(arena, space, sqlite3, "keyed.db", opened.db, unordered.items, .any);
            const ordered_count = try compare(arena, space, sqlite3, "keyed.db", opened.db, ordered.items, .same);
            errdefer std.debug.print("rows: {d} and {d}\n", .{ unordered_count, ordered_count });
            try testing.expect(unordered_count > 130 and ordered_count > 400);
        }
    }.run);
}

/// Like `large_indexed_table`, but without rowids. `h` has 100 rows for each `a`, and its items are sorted by the second column from its end.
const large_keyed_tables =
    \\CREATE TABLE g(id INT PRIMARY KEY, k INT, s TEXT, pad TEXT) WITHOUT ROWID;
    \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 100000) INSERT INTO g SELECT i, i % 100, printf('%08d', i * 7919 % 100000), printf('%0100d', i) FROM n;
    \\CREATE INDEX gk ON g(k);
    \\CREATE INDEX gs ON g(s DESC);
    \\CREATE TABLE h(pad TEXT, a INT, b TEXT, n INT, PRIMARY KEY(a, b DESC)) WITHOUT ROWID;
    \\INSERT INTO h SELECT pad, id / 100, printf('%02d', id % 100), id FROM g;
    \\CREATE INDEX hn ON h(a, n);
;

test "query: a condition on the primary key or an index of a WITHOUT ROWID table reads only the pages from the roots to the rows" {
    try forEach(struct {
        fn depthOf(path: anytype, root: u32) !usize {
            var cursor: azito.index_cursor.IndexCursor = .init(path.pager, path.usable_size, root);
            defer cursor.deinit();
            try testing.expect(try cursor.first());
            return cursor.path.depth;
        }

        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "large-keyed.db", large_keyed_tables);
            var opened: Opened = undefined;
            try opened.init(space, "large-keyed.db");
            defer opened.deinit();
            var depth: usize = 0;
            for ([_][]const u8{ "g", "h" }) |name| {
                const table = try opened.db.table(name);
                var cursor = try table.cursor();
                defer cursor.deinit();
                for (table.entry.indexes) |index| depth = @max(depth, try depthOf(&cursor.tree.keys.path, index.root_page));
            }
            try testing.expect(depth >= 2 and depth <= 4);
            // To see that there are no more items, the next leaf can be needed. That can be below another interior page.
            const one = 2 * depth;
            for ([_]struct { []const u8, usize, usize }{
                // The most pages to read, and the rows.
                .{ "SELECT pad FROM g WHERE id = 12345", one, 1 },
                .{ "SELECT pad FROM g WHERE id IS '12345' AND k > 1000", one, 0 },
                .{ "SELECT pad FROM g NOT INDEXED WHERE id = 12345", one, 1 },
                .{ "SELECT pad FROM g WHERE id = 12345 AND k = 45 ORDER BY pad", one, 1 },
                .{ "SELECT max(pad), count(*) FROM g WHERE id = 12345", one, 1 },
                .{ "SELECT pad FROM g WHERE id = 1000000", depth, 0 },
                .{ "SELECT pad FROM g WHERE id = NULL", 0, 0 },
                .{ "SELECT pad FROM g WHERE id IN (99999, 5, 50000, 5)", 3 * one, 3 },
                .{ "SELECT pad FROM g WHERE id BETWEEN 500 AND 509", one + 2, 10 },
                .{ "SELECT pad FROM g WHERE id > 99990 AND s > '0'", one + 2, 10 },
                .{ "SELECT pad FROM g WHERE id < 11 ORDER BY id DESC", one + 2, 10 },
                .{ "SELECT pad FROM g WHERE id > 5000 LIMIT 3", one + 2, 3 },
                .{ "SELECT pad FROM h WHERE a = 500 AND b = '07'", one, 1 },
                .{ "SELECT pad FROM h WHERE a = 500 AND b = '07' AND n = 50007", one, 1 },
                .{ "SELECT pad FROM h WHERE a = 500 AND b > '89'", one + 2, 10 },
                .{ "SELECT pad FROM h WHERE a IN (500, 7) AND b IN ('07', '03')", 4 * one, 4 },
                .{ "SELECT pad FROM h WHERE a = 500", one + 6, 100 },
                // An index, and then the table.
                .{ "SELECT pad FROM g WHERE s = '00012345'", one + depth, 1 },
                .{ "SELECT pad FROM g WHERE s IN ('00012345', '00099999', '00000001', '00012345')", 3 * (one + depth), 3 },
                .{ "SELECT pad FROM g WHERE s > '00099990' ORDER BY id", one + 9 * depth, 9 },
                .{ "SELECT pad FROM g WHERE s = 'nope'", one, 0 },
                .{ "SELECT pad FROM g WHERE s > NULL", 0, 0 },
                .{ "SELECT pad FROM h WHERE a = 500 AND n = 50007", one + depth, 1 },
                // The rows are on 1000 of more than 2500 pages, and below more than 100 interior pages.
                .{ "SELECT pad FROM g WHERE k = 5", 1200, 1000 },
                // The index has all that is needed, with the primary key.
                .{ "SELECT sum(id) FROM g WHERE k = 42", one + 5, 1 },
                .{ "SELECT s, id FROM g WHERE s > '00099990' ORDER BY id", one, 9 },
                .{ "SELECT b, n, a FROM h WHERE a = 500 AND n > 50089", one, 10 },
            }) |case| {
                errdefer std.debug.print("sql: {s}\n", .{case[0]});
                const pages = try countPages(&opened, case[0]);
                errdefer std.debug.print("depth {d}: {d} pages\n", .{ depth, pages });
                try testing.expect(pages <= case[1]);
                if (std.mem.find(u8, case[0], "LIMIT") != null) continue;
                const is_ordered = std.mem.find(u8, case[0], "ORDER BY") != null;
                try testing.expectEqual(case[2], try compare(arena, space, sqlite3, "large-keyed.db", opened.db, &.{case[0]}, if (is_ordered) .same else .any));
            }
            for ([_][]const u8{
                "SELECT pad FROM g NOT INDEXED WHERE s = '00012345'",
                "SELECT pad FROM g WHERE +id = 12345",
                "SELECT pad FROM g WHERE id = 12345 OR s = 'nope'",
                "SELECT pad FROM g WHERE id LIKE '12345'",
                "SELECT pad FROM g WHERE id GLOB '12345'",
                "SELECT pad FROM g WHERE s = '00012345' COLLATE nocase",
                "SELECT pad FROM h WHERE b = '07' AND +n = 50007",
            }) |sql| {
                errdefer std.debug.print("sql: {s}\n", .{sql});
                try testing.expect(try countPages(&opened, sql) > 2000);
                try testing.expectEqual(1, try compare(arena, space, sqlite3, "large-keyed.db", opened.db, &.{sql}, .any));
            }
            // If a range of an index has about as many items as the file has pages, the search ends after a few pages of the index.
            const all_pages = try countPages(&opened, "SELECT count(pad) FROM g NOT INDEXED WHERE k > 5");
            const pages = try countPages(&opened, "SELECT count(pad) FROM g WHERE k > 5");
            errdefer std.debug.print("{d} pages, and {d} without the index\n", .{ pages, all_pages });
            try testing.expect(pages <= all_pages + all_pages / 50);
        }
    }.run);
}

test "query: the primary key or an index of a WITHOUT ROWID table is never the reason to refuse a statement" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            // The index of `deep` has more levels than the table, because its items have the text three times. The primary keys of `wide` are
            // too long to collect them all.
            try create(arena, space, sqlite3, "kept-keys.db",
                \\PRAGMA page_size = 512;
                \\CREATE TABLE g(id INT PRIMARY KEY, k INT, s TEXT) WITHOUT ROWID;
                \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 2000) INSERT INTO g SELECT i, i % 100, printf('%08d', i) FROM n;
                \\CREATE INDEX gk ON g(k);
                \\CREATE TABLE deep(id INT PRIMARY KEY, a TEXT) WITHOUT ROWID;
                \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 400) INSERT INTO deep SELECT i, printf('%024d', i % 7) FROM n;
                \\CREATE INDEX da ON deep(a, a COLLATE nocase, a COLLATE rtrim);
                \\CREATE TABLE wide(id TEXT PRIMARY KEY, k INT) WITHOUT ROWID;
                \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 3900) INSERT INTO wide SELECT printf('%0300d', i), 1 FROM n;
                \\CREATE INDEX wk ON wide(k);
            );
            var opened: Opened = undefined;
            try opened.init(space, "kept-keys.db");
            defer opened.deinit();

            // The rows that are left out add nothing to what a statement can hold. Each of these holds more than the others add.
            var retried: usize = 0;
            for ([_][]const u8{
                "SELECT id, {long} || s FROM g WHERE {k = 5} ORDER BY s",
                "SELECT id, {long} || s FROM g WHERE {id > 1980} ORDER BY s DESC LIMIT 12 OFFSET 3",
                "SELECT DISTINCT id, {long} || s FROM g WHERE {k = 5}",
                "SELECT DISTINCT {long} || s FROM g WHERE {id BETWEEN 1800 AND 1820} LIMIT 15 OFFSET 2",
                "SELECT group_concat({long} || s) FROM g WHERE {k > 98}",
                "SELECT group_concat({long} || s) FROM g WHERE {id IN (5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20)}",
                "SELECT id, max({long} || s) FROM g WHERE {k = 5} GROUP BY id",
                "SELECT DISTINCT {long} || id FROM g WHERE {k = 5} LIMIT 15 OFFSET 2",
                "SELECT s FROM g WHERE {id = 5} AND {long} || s > 'x'",
                "SELECT s FROM g WHERE {id > {long} || 'x'}",
            }) |form| {
                const long = "'" ++ @as([4000]u8, @splat('y')) ++ "'";
                const with_long = try std.mem.replaceOwned(u8, arena, form, "{long}", long);
                const sql = try std.mem.replaceOwned(u8, arena, try std.mem.replaceOwned(u8, arena, with_long, "{", ""), "}", "");
                const without = try std.mem.replaceOwned(u8, arena, try std.mem.replaceOwned(u8, arena, with_long, "{", "(("), "}", ") OR 0)");
                errdefer std.debug.print("sql: {s}\n", .{sql});
                const all_pages = try countPages(&opened, without);
                try testing.expect(try countPages(&opened, sql) < all_pages);
                for ([_]usize{ 1024, 16 * 1024, 48 * 1024, 64 * 1024, 1024 * 1024 }) |max_held| {
                    errdefer std.debug.print("max_held: {d}\n", .{max_held});
                    var steady = steadyAllocator();
                    const db: *azito.Database = try .open(steady.allocator(), opened.file, .{ .max_held = max_held });
                    defer db.close();
                    const expected = try answer(arena, db, without);
                    const outcome = try answer(arena, db, sql);
                    try testing.expectEqual(expected.refusal, outcome.refusal);
                    try testing.expectEqualDeep(expected.rows, outcome.rows);
                    if (outcome.refusal) |err| try testing.expectEqual(error.TooBig, err) else {
                        // Only with what the other rows add, there is room for so much. So the whole table was read after all.
                        retried += @intFromBool(try countPagesOf(&opened, sql, .{ .max_held = max_held }) > all_pages);
                    }
                }
                _ = try compare(arena, space, sqlite3, "kept-keys.db", opened.db, &.{sql}, .any);
            }
            errdefer std.debug.print("retried: {d}\n", .{retried});
            try testing.expect(retried > 5);

            // The cache has room for the table, but at first not for the index.
            const condition = "a = '" ++ @as([23]u8, @splat('0')) ++ "3'";
            var seen_full = false;
            var seen_indexed = false;
            for (3..12) |cache_pages| {
                errdefer std.debug.print("cache: {d}\n", .{cache_pages});
                const db: *azito.Database = try .open(testing.allocator, opened.file, .{ .cache_pages = cache_pages });
                defer db.close();
                for ([_][2][]const u8{
                    .{ "SELECT id FROM deep WHERE " ++ condition, "SELECT id FROM deep WHERE +" ++ condition },
                    .{ "SELECT id FROM deep WHERE id IN (3, 150, 77)", "SELECT id FROM deep WHERE +id IN (3, 150, 77)" },
                    .{ "SELECT k FROM wide WHERE id > 'x'", "SELECT k FROM wide WHERE +id > 'x'" },
                }) |case| {
                    errdefer std.debug.print("sql: {s}\n", .{case[0]});
                    const expected = try answer(arena, db, case[1]);
                    const outcome = try answer(arena, db, case[0]);
                    try testing.expectEqual(expected.refusal, outcome.refusal);
                    try testing.expectEqualDeep(expected.rows, outcome.rows);
                }
                const table = try db.table("deep");
                var cursor = try table.cursor();
                defer cursor.deinit();
                if (cursor.first()) |_| {} else |_| continue;
                const path = &cursor.tree.keys.path;
                path.reset(.none);
                var of_index: azito.index_cursor.IndexCursor = .init(path.pager, path.usable_size, table.entry.indexes[1].root_page);
                defer of_index.deinit();
                if (of_index.first()) |_| {
                    seen_indexed = true;
                } else |err| {
                    try testing.expectEqual(error.CacheFull, err);
                    seen_full = true;
                }
            }
            try testing.expect(seen_full and seen_indexed);

            // The whole table is read after a part of the index.
            const wide = "SELECT count(id) FROM wide WHERE k = 1";
            try testing.expect(try countPages(&opened, wide) > try countPages(&opened, "SELECT count(id) FROM wide WHERE +k = 1"));
            try testing.expectEqual(1, try compare(arena, space, sqlite3, "kept-keys.db", opened.db, &.{wide}, .same));
        }
    }.run);
}

test "query: a value that a primary key would be searched for is refused only if a row needs it" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            try create(arena, space, sqlite3, "keyed-values.db",
                \\CREATE TABLE p(a INT, b TEXT, n INT, PRIMARY KEY(a, b)) WITHOUT ROWID;
                \\INSERT INTO p VALUES (1, 'x', 10), (1, 'y', 20), (2, 'x', 30), (3, 'z', 20);
                \\CREATE INDEX pn ON p(n);
            );
            var opened: Opened = undefined;
            try opened.init(space, "keyed-values.db");
            defer opened.deinit();
            const at_thirty = "abs(CASE WHEN n = 30 THEN -9223372036854775807 - 1 ELSE n END) > 0";
            for ([_]struct { []const u8, usize, ?Error }{
                .{ "a = {F}", 0, error.IntegerOverflow },
                .{ "a IN (1, {F}, 2)", 0, error.IntegerOverflow },
                .{ "a = 1 AND b = {F}", 0, error.IntegerOverflow },
                .{ "a > 1 AND a < {F}", 0, error.IntegerOverflow },
                .{ "n = {F}", 0, error.IntegerOverflow },
                // No row gets to the value.
                .{ "a = 9 AND b = {F}", 0, null },
                .{ "a > 9 AND a < {F}", 0, null },
                .{ "n = 9 AND a = {F}", 0, null },
                // The other conditions are not computed for the rows that are left out.
                .{ at_thirty ++ " AND a = 1", 2, null },
                .{ at_thirty ++ " AND a = 2", 0, error.IntegerOverflow },
                .{ at_thirty ++ " AND n = 20", 2, null },
                .{ at_thirty ++ " AND +n = 20", 1, error.IntegerOverflow },
            }) |case| {
                const sql = try std.fmt.allocPrint(arena, "SELECT a, b FROM p WHERE {s}", .{try std.mem.replaceOwned(u8, arena, case[0], "{F}", limit_failing)});
                errdefer std.debug.print("sql: {s}\n", .{sql});
                const outcome = try answer(arena, opened.db, sql);
                try testing.expectEqual(case[2], outcome.refusal);
                try testing.expectEqual(case[1], outcome.rows.len);
                // sqlite3 computes the value before the first row, and refuses it even if no row needs it. Older versions compute some parts at other times.
                if (!is_old and (case[2] != null or std.mem.find(u8, case[0], "{F}") == null)) _ = try compare(arena, space, sqlite3, "keyed-values.db", opened.db, &.{sql}, .any);
            }
        }
    }.run);
}

test "query: an item of an index without a row in a WITHOUT ROWID table is corrupt" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            // The index of `t` is changed into that of `other`, which has two more rows.
            try create(arena, space, sqlite3, "missing-key.db", schema_tests.allow_schema_changes ++
                \\CREATE TABLE t(id TEXT PRIMARY KEY, a, b) WITHOUT ROWID;
                \\INSERT INTO t(id, a) VALUES ('k1', 'x'), ('k2', 'x'), ('k5', 'x'), ('k6', 'z');
                \\CREATE INDEX ta ON t(a);
                \\CREATE TABLE other(id TEXT PRIMARY KEY, a) WITHOUT ROWID;
                \\INSERT INTO other VALUES ('k1', 'x'), ('k2', 'x'), ('k3', 'x'), ('k5', 'x'), ('k6', 'z'), ('k7', 'after');
                \\CREATE INDEX oa ON other(a);
                \\UPDATE sqlite_schema SET rootpage = (SELECT rootpage FROM sqlite_schema WHERE name = 'oa') WHERE name = 'ta';
            );
            var opened: Opened = undefined;
            try opened.init(space, "missing-key.db");
            defer opened.deinit();
            for ([_]struct { []const u8, usize, ?Error }{
                .{ "a = 'z'", 1, null },
                .{ "a = 'nope'", 0, null },
                .{ "a = 'x'", 2, error.Corrupt },
                .{ "a = 'after'", 0, error.Corrupt },
                // The row is not needed, or the index is not used.
                .{ "a = 'x' LIMIT 2", 2, null },
                .{ "a = 'x' AND id = 'k5'", 1, null },
                .{ "+a = 'x'", 3, null },
            }) |case| {
                errdefer std.debug.print("WHERE {s}\n", .{case[0]});
                const outcome = try answer(arena, opened.db, try std.fmt.allocPrint(arena, "SELECT id, b FROM t WHERE {s}", .{case[0]}));
                try testing.expectEqual(case[2], outcome.refusal);
                try testing.expectEqual(case[1], outcome.rows.len);
            }
            // If the table is not needed, sqlite3 does not notice this either.
            try testing.expectEqual(4, try compare(arena, space, sqlite3, "missing-key.db", opened.db, &.{"SELECT id, a FROM t WHERE a = 'x'"}, .any));
        }
    }.run);
}

const joined_indexes = joined_tables ++
    \\
    \\CREATE INDEX bk ON b(k);
    \\CREATE INDEX by ON b(y);
    \\CREATE INDEX byn ON b(y COLLATE NOCASE);
    \\CREATE INDEX bky ON b(k, y DESC);
    \\CREATE TABLE q(pk INTEGER PRIMARY KEY, x TEXT, k TEXT);
    \\INSERT INTO q VALUES (1, 'p', '1'), (2, 'P', '01'), (3, 'Q', '2'), (4, NULL, NULL);
    \\CREATE INDEX qx ON q(x);
    \\CREATE INDEX qxn ON q(x COLLATE NOCASE);
    \\CREATE INDEX qk ON q(k);
    \\CREATE TABLE m(r REAL, x TEXT COLLATE NOCASE, v, PRIMARY KEY(x DESC, r)) WITHOUT ROWID;
    \\INSERT INTO m VALUES (1, 'p', 1), (2, 'P', '1'), (2.5, 'q', 2.0), (3, 'Q', NULL), (1, 'z', x'31');
    \\CREATE INDEX mr ON m(r DESC);
    \\CREATE INDEX mv ON m(v, x COLLATE BINARY);
;

test "query: a join on indexed columns has the answers of sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "joined-indexes.db", joined_indexes);
            var opened: Opened = undefined;
            try opened.init(space, "joined-indexes.db");
            defer opened.deinit();
            // The rows with a `CROSS JOIN`, and with a `LEFT JOIN`.
            for ([_]struct { usize, usize, []const u8 }{
                // The left side of `=` decides the collation.
                .{ 2, 3, "a {J} b{N} ON a.x = b.y" },
                .{ 0, 3, "a {J} b{N} ON b.y = a.x" },
                .{ 2, 3, "a {J} b{N} ON b.y = a.x COLLATE nocase" },
                .{ 0, 3, "a {J} b{N} ON a.x COLLATE binary = b.y" },
                .{ 0, 3, "a {J} b{N} ON a.x = b.y COLLATE rtrim" },
                .{ 3, 4, "a {J} q{N} ON a.x = q.x" },
                .{ 1, 3, "a {J} q{N} ON q.x = a.x" },
                // NULL is equal to NULL only for `IS`.
                .{ 2, 4, "a {J} b{N} ON a.k = b.k" },
                .{ 3, 4, "a {J} b{N} ON a.k IS b.k" },
                .{ 3, 4, "a {J} b{N} ON b.k IS a.k" },
                // Two numbers are compared, so a text in an index is in another order.
                .{ 4, 6, "b {J} q{N} ON b.k = q.k" },
                .{ 4, 6, "b {J} q{N} ON q.k = b.k" },
                .{ 4, 6, "q {J} b{N} ON q.k = b.k" },
                .{ 2, 4, "b {J} q{N} ON q.k = b.k || ''" },
                .{ 0, 3, "a {J} q{N} ON q.k = a.k" },
                .{ 2, 3, "a {J} q{N} ON q.k = CAST(a.k AS TEXT)" },
                .{ 2, 3, "a {J} q{N} ON q.k = +a.k" },
                // Several conditions, with constants and ranges beside a value of the other table.
                .{ 1, 3, "a {J} b{N} ON b.k = a.k AND b.y = 'pp'" },
                .{ 1, 3, "a {J} b{N} ON b.k = a.k AND b.y > 'p'" },
                .{ 1, 3, "a {J} b{N} ON b.k = a.k AND b.id > 1" },
                .{ 2, 4, "a {J} b{N} ON b.k = a.k AND b.y IN ('p', 'pp', 'x')" },
                .{ 1, 3, "a {J} b{N} ON b.k = 1 AND b.y = a.x || 'p' COLLATE nocase AND a.id = 1" },
                .{ 6, 6, "a {J} b{N} ON b.k = 1" },
                .{ 6, 6, "a {J} b{N} ON b.y BETWEEN 'p' AND 'q' ORDER BY a.id DESC, b.id DESC" },
                .{ 3, 3, "a {J} b{N} ON b.k IS NULL" },
                .{ 3, 3, "a {J} b{N} ON b.k IS NULL AND b.y = 'n'" },
                // The same table twice, a value from two tables, and a row of NULLs.
                .{ 5, 6, "b {J} b c{N} ON c.k IS b.k AND c.y >= 'n'" },
                .{ 4, 6, "a {J} b{N} ON b.k = a.k {J} q{N} ON q.x = b.y OR q.k = b.k" },
                .{ 1, 4, "a {J} b{N} ON b.k = a.k {J} q{N} ON q.x = b.y" },
                .{ 1, 4, "a {J} b{N} ON b.k = a.k {J} b c{N} ON c.y = b.y || substr(a.x, 9) AND c.y = 'p'" },
                .{ 0, 3, "a {J} q{N} ON q.x = a.x AND 0 {J} q r{N} ON r.x IS q.x" },
                // The primary key and the indexes of a table without rowids.
                .{ 4, 5, "a {J} m{N} ON a.x = m.x" },
                .{ 4, 5, "a {J} m{N} ON m.x = a.x" },
                .{ 1, 3, "a {J} m{N} ON m.x = a.x AND m.r = a.k" },
                .{ 2, 4, "a {J} m{N} ON m.x = a.x AND m.r < 2.5" },
                .{ 3, 4, "a {J} m{N} ON m.r = a.k" },
                .{ 2, 3, "a {J} m{N} ON m.v = a.k" },
                .{ 3, 3, "a {J} m{N} ON m.v IS a.k" },
                .{ 2, 5, "b {J} m{N} ON m.x = b.y AND m.v = b.k" },
                .{ 15, 15, "a {J} m{N} ON m.x >= ''" },
                .{ 6, 6, "a {J} m{N} ON m.r = 1" },
                .{ 2, 5, "m {J} b{N} ON b.k = m.r AND b.y = m.x" },
            }) |case| for ([_]usize{ case[0], case[1] }, [_][]const u8{ "CROSS JOIN", "LEFT JOIN" }) |expected, join| for ([_][]const u8{ "*", "count(*)" }) |columns| {
                if (columns[0] != '*' and std.mem.find(u8, case[2], "ORDER BY") != null) continue;
                const form = try std.fmt.allocPrint(arena, "SELECT {s} FROM {s}", .{ columns, try std.mem.replaceOwned(u8, arena, case[2], "{J}", join) });
                const sql = try std.mem.replaceOwned(u8, arena, form, "{N}", "");
                errdefer std.debug.print("sql: {s}\n", .{sql});
                const count = try compare(arena, space, sqlite3, "joined-indexes.db", opened.db, &.{sql}, .any);
                const outcome = try answer(arena, opened.db, sql);
                try testing.expectEqual(expected, if (columns[0] == '*') count else @as(usize, @intCast(outcome.rows[0][0].integer)));
                // Not even the order of the rows is another one.
                const without = try answer(arena, opened.db, try std.mem.replaceOwned(u8, arena, form, "{N}", " NOT INDEXED"));
                try testing.expectEqualDeep(without.rows, outcome.rows);
            };
            // The `WHERE` does not tell which rows match in a `LEFT JOIN`, unless it leaves out the rows of NULLs.
            for ([_]struct { usize, []const u8 }{
                .{ 1, "SELECT a.id, b.id FROM a LEFT JOIN b ON b.y = 'p' WHERE b.k IS a.k" },
                .{ 1, "SELECT a.id, b.id FROM a LEFT JOIN b ON b.y = 'p' WHERE b.k = a.k" },
                .{ 1, "SELECT a.id, b.id FROM a LEFT JOIN b ON b.k = a.k WHERE b.y IS NULL AND a.id = 2" },
                .{ 2, "SELECT a.id, b.id FROM a LEFT JOIN b ON b.k = a.k WHERE b.y IS NULL" },
                .{ 2, "SELECT a.id, b.id FROM a LEFT JOIN b ON b.id > 1 WHERE b.k = a.k OR b.k = a.id" },
                .{ 2, "SELECT a.id, b.id FROM a JOIN b USING (k)" },
                .{ 2, "SELECT x, y FROM a, b WHERE b.k = a.k" },
                .{ 1, "SELECT a.id AS n, b.id FROM a, b WHERE b.k = n AND b.y = 'Q'" },
                .{ 2, "SELECT a.id, b.id FROM a RIGHT JOIN b ON b.k = a.k WHERE a.id > 0" },
                .{ 4, "SELECT a.id, b.id FROM a RIGHT JOIN b ON b.k = a.k" },
                .{ 6, "SELECT a.id, b.id FROM a FULL JOIN b ON b.k = a.k" },
                .{ 2, "SELECT b.k, count(*), group_concat(q.pk + 0 * b.id) FROM b LEFT JOIN q ON q.x = b.y GROUP BY b.k HAVING b.k IS NOT 1 ORDER BY b.k" },
                .{ 3, "SELECT DISTINCT b.y FROM a JOIN b ON b.k >= 1 ORDER BY b.y" },
                .{ 2, "SELECT b.y, a.x FROM a JOIN b ON b.k = a.k ORDER BY b.y DESC LIMIT 2" },
                .{ 1, "SELECT b.y, a.x FROM a JOIN b ON b.k = a.k ORDER BY b.y LIMIT 5 OFFSET 1" },
                // The tables are read in another order than the written one, which changes nothing about the columns, the value of a `USING`, and the collation.
                .{ 3, "SELECT a.id, pk FROM a JOIN q USING (x)" },
                .{ 1, "SELECT a.id, pk FROM q JOIN a USING (x)" },
                .{ 1, "SELECT * FROM q JOIN a USING (x)" },
                .{ 1, "SELECT x, a.x, q.x, * FROM q INNER JOIN a USING (x)" },
                .{ 0, "SELECT * FROM q NATURAL JOIN a" },
                .{ 3, "SELECT * FROM q, a WHERE a.x = q.x" },
                .{ 1, "SELECT *, a.*, q.* FROM q, a WHERE q.x = a.x" },
                .{ 2, "SELECT * FROM b JOIN a USING (k) JOIN q ON q.pk = b.id" },
                .{ 1, "SELECT rowid, v, y FROM w, b WHERE w.v = +b.y" },
                .{ 4, "SELECT * FROM m JOIN a ON a.x = m.x" },
                .{ 0, "SELECT * FROM m JOIN a ON m.r = a.k AND m.x = a.x COLLATE binary" },
                .{ 2, "SELECT * FROM m, q, a WHERE m.x = a.x AND q.pk = m.v AND a.id = 1 AND q.k = '1'" },
                .{ 3, "SELECT q.pk, a.id FROM q JOIN a ON a.x = q.x ORDER BY q.pk" },
                .{ 3, "SELECT q.pk, a.id FROM q JOIN a ON a.x = q.x ORDER BY q.pk DESC, a.id DESC" },
                .{ 3, "SELECT q.pk, a.id FROM q JOIN a ON a.x = q.x ORDER BY a.id DESC, q.rowid" },
                .{ 1, "SELECT q.pk, a.id FROM q JOIN a ON a.x = q.x ORDER BY q.pk LIMIT 1 OFFSET 1" },
                .{ 3, "SELECT a.id || q.x FROM q JOIN a ON a.x = q.x ORDER BY q.pk" },
                .{ 2, "SELECT DISTINCT a.id FROM q JOIN a ON a.x = q.x ORDER BY 1" },
                .{ 1, "SELECT count(*), sum(pk), min(pk), max(a.id) FROM q JOIN a ON a.x = q.x" },
                .{ 2, "SELECT a.id, count(*), sum(q.pk) FROM q JOIN a ON a.x = q.x GROUP BY a.id HAVING a.id < 3 ORDER BY a.id" },
                .{ 1, "SELECT a.id, count(*) FROM q JOIN a ON a.x = q.x GROUP BY a.id ORDER BY a.id DESC LIMIT 1" },
                .{ 3, "SELECT a.id, pk FROM q JOIN a ON a.x = q.x AND (a.id > 0) IS TRUE" },
                // A value of two tables, and a table that has nothing to do with the others.
                .{ 2, "SELECT * FROM q, a, b WHERE q.pk = a.id + b.id AND b.k = 1 AND a.id = 2" },
                .{ 9, "SELECT q.pk, a.id, c.z FROM q, c, a WHERE q.x = a.x COLLATE nocase" },
                // These stay in the written order.
                .{ 3, "SELECT a.id, pk FROM q CROSS JOIN a ON a.x = q.x" },
                .{ 3, "SELECT a.id, pk FROM q JOIN a ON a.x = q.x AND abs(pk) > 0" },
                .{ 2, "SELECT a.id, pk FROM q JOIN a ON a.x = q.x WHERE a.x LIKE 'p'" },
                .{ 4, "SELECT a.id, pk FROM q LEFT JOIN a ON a.x = q.x" },
            }) |case| {
                errdefer std.debug.print("sql: {s}\n", .{case[1]});
                try testing.expectEqual(case[0], try compare(arena, space, sqlite3, "joined-indexes.db", opened.db, &.{case[1]}, if (std.mem.find(u8, case[1], "ORDER BY") == null) .any else .same));
            }
        }
    }.run);
}

/// The most levels of `table` and its indexes, each of which has rows.
fn deepestTree(db: *azito.Database, table: []const u8) !usize {
    const entry = (try db.table(table)).entry;
    var cursor = try (try db.table(table)).cursor();
    defer cursor.deinit();
    try testing.expect(try cursor.first());
    const path = switch (cursor.tree) {
        inline else => |*tree| &tree.path,
    };
    var deepest = path.depth;
    for (entry.indexes) |index| {
        var of_index: azito.index_cursor.IndexCursor = .init(path.pager, path.usable_size, index.root_page);
        defer of_index.deinit();
        try testing.expect(try of_index.first());
        deepest = @max(deepest, of_index.path.depth);
    }
    return deepest;
}

test "query: a join on an indexed column reads only as many pages as the rows of the first table need" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            const database = "large-joins.db";
            try create(arena, space, sqlite3, database, large_indexed_table ++
                \\
                \\CREATE TABLE h(id INTEGER PRIMARY KEY, s TEXT);
                \\INSERT INTO h SELECT id, s FROM g;
                \\CREATE TABLE keyed(s TEXT PRIMARY KEY, n INT, pad TEXT) WITHOUT ROWID;
                \\INSERT INTO keyed SELECT s, id, pad FROM g WHERE id <= 20000;
                \\CREATE INDEX kn ON keyed(n);
            );
            var opened: Opened = undefined;
            try opened.init(space, database);
            defer opened.deinit();
            var depth: usize = 0;
            for ([_][]const u8{ "g", "h", "keyed" }) |table| depth = @max(depth, try deepestTree(opened.db, table));
            try testing.expect(depth <= 3);
            // From the roots of the index and of the table to one row. To see that there are no more items, the next leaf can be needed.
            const both = 2 * depth + 1;
            for ([_]struct { []const u8, usize, usize }{
                // The most pages to read besides those of `h`, and the rows.
                .{ "SELECT g.pad FROM h JOIN g ON g.s = h.s WHERE h.id <= 10", 10 * both, 10 },
                .{ "SELECT g.pad FROM h, g WHERE h.s IS g.s AND h.id <= 10 ORDER BY g.pad", 10 * both, 10 },
                .{ "SELECT g.pad FROM h LEFT JOIN g ON g.s = h.s WHERE h.id <= 10", 10 * both, 10 },
                .{ "SELECT g.pad FROM h LEFT JOIN g ON g.s = h.s || 'x' WHERE h.id <= 10", 10 * (depth + 1), 10 },
                .{ "SELECT g.pad FROM h LEFT JOIN g ON g.k > 0 WHERE h.id <= 10 AND g.s = h.s", 10 * both, 10 },
                .{ "SELECT count(*), max(g.pad) FROM h JOIN g ON g.s = h.s WHERE h.id <= 10", 10 * both, 1 },
                // The index has all that is needed.
                .{ "SELECT g.id, g.s FROM h JOIN g ON g.s = h.s WHERE h.id <= 10", 10 * (depth + 1), 10 },
                // The same value of `k` has 1000 rows, so that index would be worse, although it comes first.
                .{ "SELECT g.pad FROM h JOIN g ON g.s = h.s WHERE h.id <= 10 AND g.k = 5", 10 * both, 1 },
                .{ "SELECT g.pad FROM h JOIN g ON g.k = 5 AND g.s = h.s WHERE h.id <= 10", 10 * both, 1 },
                // A constant is looked for only once, in any of the tables.
                .{ "SELECT g.pad FROM h JOIN g ON g.s = '00012345' WHERE h.id <= 10", both, 10 },
                .{ "SELECT g.pad FROM h JOIN g ON g.s IN ('00012345', '00000001') WHERE h.id <= 10", 2 * both, 20 },
                .{ "SELECT g.pad FROM h JOIN g ON g.s > '00099997' WHERE h.id <= 10", 2 * both, 20 },
                .{ "SELECT g.id FROM h JOIN g ON g.s > '00099997' WHERE h.id <= 10", depth + 1, 20 },
                .{ "SELECT g.pad FROM g JOIN h ON h.id = g.id WHERE g.s = '00012345'", both, 1 },
                .{ "SELECT g.pad FROM g JOIN keyed ON keyed.s = g.s WHERE g.s IN ('00007919', '00015838')", 2 * both + 2 * depth, 2 },
                // Without rowids.
                .{ "SELECT keyed.pad FROM h JOIN keyed ON keyed.s = h.s WHERE h.id <= 10", 10 * (depth + 1), 10 },
                .{ "SELECT keyed.pad FROM h JOIN keyed NOT INDEXED ON keyed.s = h.s WHERE h.id <= 10", 10 * (depth + 1), 10 },
                .{ "SELECT keyed.pad FROM h JOIN keyed ON keyed.n = h.id + 7 WHERE h.id <= 10", 10 * both, 10 },
                .{ "SELECT keyed.s FROM h LEFT JOIN keyed ON keyed.n = h.id + 7 WHERE h.id <= 10", 10 * (depth + 1), 10 },
                .{ "SELECT keyed.pad FROM h JOIN keyed ON keyed.n BETWEEN 5 AND 6 WHERE h.id <= 10", 2 * both, 20 },
                // Three tables.
                .{ "SELECT i.pad FROM h JOIN g ON g.s = h.s LEFT JOIN g i ON i.s = g.s AND i.pad = g.pad WHERE h.id <= 10", 20 * both, 10 },
                .{ "SELECT keyed.pad FROM h LEFT JOIN g ON g.s = h.s JOIN keyed ON keyed.n = g.id WHERE h.id <= 10", 20 * both, 10 },
                // The table of which only ten rows count is written after the others.
                .{ "SELECT count(*), sum(h.id+g.id) FROM g JOIN h ON h.s=g.s WHERE h.id<=10", 10 * (depth + 1), 1 },
                .{ "SELECT g.pad FROM g JOIN h ON h.s = g.s WHERE h.id <= 10", 10 * both, 10 },
                .{ "SELECT g.pad FROM g, h WHERE h.s IS g.s AND h.id <= 10 ORDER BY g.id", 10 * both, 10 },
                .{ "SELECT g.pad FROM g INNER JOIN h USING (s) WHERE h.id <= 10 ORDER BY g.id DESC LIMIT 3", 10 * both, 3 },
                .{ "SELECT abs(g.id) FROM g JOIN h ON h.id = g.id AND g.s = h.s WHERE h.id <= 10", 10 * both, 10 },
                .{ "SELECT g.k, count(*) FROM g JOIN h ON h.s = g.s GROUP BY g.k, h.id HAVING h.id <= 10", 10 * both, 10 },
                .{ "SELECT keyed.pad FROM keyed NOT INDEXED, h WHERE keyed.s = h.s AND h.id <= 10", 10 * (depth + 1), 10 },
                .{ "SELECT i.pad FROM g i, keyed, h WHERE i.s = keyed.s AND keyed.n = h.id + 7 AND h.id <= 10", 20 * both, 10 },
            }) |case| {
                errdefer std.debug.print("sql: {s}\n", .{case[0]});
                const pages = try countPages(&opened, case[0]);
                errdefer std.debug.print("depth {d}: {d} pages\n", .{ depth, pages });
                try testing.expect(pages <= depth + 1 + case[1]);
                try testing.expectEqual(case[2], try compare(arena, space, sqlite3, database, opened.db, &.{case[0]}, .any));
            }
            // Where no index helps, each table is read only once, in whatever order its rows are needed. What an index finds for a constant is read only once too.
            const of_h = try countPages(&opened, "SELECT count(s) FROM h");
            const of_keyed = try countPages(&opened, "SELECT count(pad) FROM keyed");
            const of_five = try countPages(&opened, "SELECT count(pad) FROM g WHERE k = 5");
            // More than the cache has room for.
            try testing.expect(of_h > 400);
            const joined = "SELECT count(*), sum(x.id+y.id) FROM h x JOIN h y ON x.s=y.s";
            try testing.expectEqualStrings("100000, 10000100000", try formatRow(arena, (try answer(arena, opened.db, joined)).rows[0]));
            for ([_]struct { []const u8, usize }{
                .{ joined, 2 * of_h },
                // These need one page of the first table.
                .{ "SELECT x.id, y.id FROM h x LEFT JOIN h y ON y.s IS x.s WHERE x.id <= 5", of_h },
                .{ "SELECT x.id, y.id FROM h x JOIN h y ON y.s = x.s || '' AND x.id < y.id + 1 WHERE x.id <= 5", of_h },
                .{ "SELECT x.id, z.id FROM h x JOIN h y USING (s) JOIN h z ON z.s = y.s WHERE x.id <= 5", 2 * of_h },
                .{ "SELECT x.id, y.id FROM h x LEFT JOIN h y ON y.s = x.s AND y.id <= 50000 WHERE x.id <= 5", of_h },
                .{ "SELECT x.id, y.n FROM h x JOIN keyed y ON y.pad = substr('{zeros}' || x.id, -100) WHERE x.id <= 5", of_keyed },
                .{ "SELECT h.id, g.id FROM h JOIN g ON g.pad = substr('{zeros}' || h.id, -100) AND g.k = 5 WHERE h.id <= 5", of_five },
            }) |case| {
                const sql = try std.mem.replaceOwned(u8, arena, case[0], "{zeros}", &@as([100]u8, @splat('0')));
                errdefer std.debug.print("sql: {s}\n", .{sql});
                const pages = try countPages(&opened, sql);
                errdefer std.debug.print("{d} pages, {d} in h\n", .{ pages, of_h });
                try testing.expect(pages <= case[1] + 2 * both);
                try testing.expect(try compare(arena, space, sqlite3, database, opened.db, &.{sql}, .any) > 0);
            }
            // Nothing is read after the last row that is needed.
            try testing.expectEqual(try countPages(&opened, "SELECT x.id FROM h x JOIN h y NOT INDEXED ON y.s = x.s LIMIT 1"), try countPages(&opened, "SELECT x.id FROM h x JOIN h y ON y.s = x.s LIMIT 1"));
            // In these, the second table is still read for each of three rows.
            for ([_][]const u8{
                "h x JOIN h y NOT INDEXED ON y.s = x.s",
                "h x JOIN h y ON +y.s = x.s",
                "h x JOIN h y ON y.s = x.s OR y.s = 'x'",
                "h x JOIN h y ON y.s LIKE x.s",
                "h x JOIN h y ON y.s GLOB x.s",
                "h x JOIN h y ON y.s >= x.s AND y.s <= x.s",
                "h x LEFT JOIN h y ON y.id > 0 AND y.s IS x.s || '' AND 0 RIGHT JOIN h z ON z.id = 1 AND x.s IS NOT 0",
            }) |from| {
                const sql = try std.fmt.allocPrint(arena, "SELECT count(*) FROM {s} WHERE x.id <= 3", .{from});
                errdefer std.debug.print("sql: {s}\n", .{sql});
                const pages = try countPages(&opened, sql);
                errdefer std.debug.print("{d} pages, {d} in h\n", .{ pages, of_h });
                try testing.expect(pages >= 3 * (of_h - depth));
            }
            // None of these looks for the rows of the second table with an index.
            for ([_][]const u8{
                "SELECT g.pad FROM h JOIN g NOT INDEXED ON g.s = h.s WHERE h.id = 1",
                "SELECT g.pad FROM h JOIN g ON +g.s = h.s WHERE h.id = 1",
                "SELECT g.pad FROM h JOIN g ON g.s = h.s COLLATE nocase WHERE h.id = 1",
                "SELECT g.pad FROM h JOIN g ON g.s = h.s OR g.s = 'x' WHERE h.id = 1",
                "SELECT g.pad FROM h JOIN g ON g.s LIKE h.s WHERE h.id = 1",
                "SELECT g.pad FROM h JOIN g ON g.s GLOB h.s WHERE h.id = 1",
                "SELECT g.pad FROM h JOIN g ON g.s BETWEEN h.s AND h.s WHERE h.id = 1",
                // Two numbers are compared, and the texts are not in their order.
                "SELECT g.pad FROM h JOIN g ON g.s = h.id WHERE h.id = 1",
                // The `WHERE` does not tell which rows match.
                "SELECT g.pad FROM h LEFT JOIN g ON g.k >= 0 AND g.id = g.s / 7919 WHERE h.id = 1 AND g.s IS h.s",
                // The first of these tables is read first, although there are only ten rows of the other one.
                "SELECT g.pad FROM g CROSS JOIN h ON h.id = g.id AND h.s = g.s WHERE h.id <= 10",
                "SELECT g.pad FROM g LEFT JOIN h ON h.id = g.id AND h.s = g.s WHERE h.id <= 10",
                "SELECT g.pad FROM g JOIN h ON h.id = g.id AND h.s = g.s WHERE h.id <= 10 AND abs(h.id) < 11",
                "SELECT g.pad FROM g JOIN h ON h.id = g.id AND h.s = g.s AND h.s GLOB '*' WHERE h.id <= 10",
                "SELECT h.s NOT LIKE 'x' AS n FROM g JOIN h ON h.id = g.id AND h.s = g.s WHERE h.id <= 10 AND n",
                // Beside these, every table is read as a whole, also if the join turns out to be an ordinary one.
                "SELECT g.pad FROM h RIGHT JOIN g ON g.s = h.s WHERE h.id = 1",
                "SELECT g.pad FROM h FULL JOIN g ON g.s = h.s WHERE h.id = 1 AND g.id = 1",
            }) |sql| {
                errdefer std.debug.print("sql: {s}\n", .{sql});
                const pages = try countPages(&opened, sql);
                errdefer std.debug.print("{d} pages\n", .{pages});
                // `FULL` is read as an ordinary join by the rowid.
                const is_single = std.mem.find(u8, sql, "g.id = 1") != null;
                try testing.expect(if (is_single) pages <= 2 * depth else pages > 2000);
                _ = try compare(arena, space, sqlite3, database, opened.db, &.{sql}, .any);
            }
        }
    }.run);
}

test "query: as many tables as there can be are joined by indexes with the usual cache" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "chain.db",
                \\PRAGMA page_size = 512;
                \\CREATE TABLE n(id INTEGER PRIMARY KEY, k INT, next INT);
                \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 20000) INSERT INTO n SELECT i, i * 7919 % 20000, i + 1 FROM n;
                \\CREATE INDEX nk ON n(k);
                \\CREATE TABLE w(k INT PRIMARY KEY, next INT) WITHOUT ROWID;
                \\INSERT INTO w SELECT k, next FROM n;
            );
            var opened: Opened = undefined;
            try opened.init(space, "chain.db");
            defer opened.deinit();
            const depth = 3;
            for ([_][]const u8{ "n", "w" }) |table| try testing.expectEqual(depth, try deepestTree(opened.db, table));
            const default_cache = (azito.Database.Options{}).cache_pages;
            try testing.expectEqual(256, default_cache);
            for ([_]struct { []const u8, []const u8, usize }{
                // The next value is only in the table, in the index too, or in a table without rowids.
                .{ "n", "next", 2 * depth + 1 },
                .{ "n", "id", depth + 1 },
                .{ "w", "next", depth + 1 },
            }) |case| for ([_][]const u8{ "CROSS", "LEFT", "INNER" }) |join| {
                const table, const value, const pages_per_row = case;
                var sql: Io.Writer.Allocating = .init(arena);
                const last = azito.resolve.max_tables - 1;
                if (join[0] == 'I') {
                    // Only the order from the last one to the first finds each of them.
                    try sql.writer.print("SELECT t{d}.{s} FROM {s} t{d}", .{ last, value, table, last });
                    for (0..last) |i| try sql.writer.print(" JOIN {s} t{d} ON t{d}.k = t{d}.{s}", .{ table, last - 1 - i, last - i, last - 1 - i, value });
                } else {
                    try sql.writer.print("SELECT t{d}.{s} FROM {s} t0", .{ last, value, table });
                    for (1..last + 1) |i| try sql.writer.print(" {s} JOIN {s} t{d} ON t{d}.k = t{d}.{s}", .{ join, table, i, i, i - 1, value });
                }
                try sql.writer.writeAll(" WHERE t0.k = 5");
                errdefer std.debug.print("sql: {s}\n", .{sql.written()});
                // If it had started again without the indexes, it would have read all of the table.
                const pages = try countPages(&opened, sql.written());
                errdefer std.debug.print("{d} pages\n", .{pages});
                try testing.expect(pages <= azito.resolve.max_tables * pages_per_row);
                try testing.expectEqual(1, try compare(arena, space, sqlite3, "chain.db", opened.db, &.{sql.written()}, .any));
            };
        }
    }.run);
}

test "query: an index is never the reason to refuse a join" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            // In `hot`, a search for 2 finds so many items that it is given up, and some rowids are missing. The index of `deep` has more levels than the table.
            try create(arena, space, sqlite3, "kept-joins.db",
                \\PRAGMA page_size = 512;
                \\CREATE TABLE a(id INTEGER PRIMARY KEY, k INT, t TEXT);
                \\INSERT INTO a VALUES (1, NULL, NULL), (2, 5, printf('%090d', 3)), (3, 1, 'none'), (4, 2, printf('%090d', 5)), (5, 5, printf('%090d', 3));
                \\CREATE TABLE g(id INTEGER PRIMARY KEY, k INT, s TEXT);
                \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 2000) INSERT INTO g SELECT i, i % 100, printf('%08d', i) FROM n;
                \\CREATE INDEX gk ON g(k);
                \\CREATE TABLE w(id INT PRIMARY KEY, k INT, s TEXT) WITHOUT ROWID;
                \\INSERT INTO w SELECT * FROM g;
                \\CREATE INDEX wk ON w(k);
                \\CREATE TABLE hot(id INTEGER PRIMARY KEY, k INT, s TEXT);
                \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 6000) INSERT INTO hot SELECT i, CASE WHEN i > 5998 THEN 1 ELSE 2 END, printf('%08d', i) FROM n WHERE i % 50 <> 7;
                \\CREATE INDEX hk ON hot(k);
                \\CREATE TABLE hotw(id INT PRIMARY KEY, k INT, s TEXT) WITHOUT ROWID;
                \\INSERT INTO hotw SELECT * FROM hot;
                \\CREATE INDEX hwk ON hotw(k);
                \\CREATE TABLE deep(id INTEGER PRIMARY KEY, a TEXT);
                \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 200) INSERT INTO deep SELECT i, printf('%090d', i % 7) FROM n;
                \\CREATE INDEX da ON deep(a);
            );
            var opened: Opened = undefined;
            try opened.init(space, "kept-joins.db");
            defer opened.deinit();

            // The rows that an index leaves out add nothing to what a statement can hold. Each of these holds more than the others add.
            var retried: usize = 0;
            for ([_][]const u8{
                "SELECT a.id, {long} || g.s FROM a CROSS JOIN g{N} ON g.k = a.k ORDER BY g.s, a.id",
                "SELECT a.id, {long} || g.s FROM a CROSS JOIN g{N} ON g.k = 5 WHERE a.id < 3 ORDER BY g.s, a.id",
                "SELECT a.id, {long} || g.s FROM a LEFT JOIN g{N} ON g.k = a.k ORDER BY g.s DESC, a.id LIMIT 12 OFFSET 3",
                "SELECT a.id, {long} || g.s FROM g{N} JOIN a ON a.id = g.k WHERE g.k IN (2, 5) ORDER BY g.s, a.id",
                // Some rows were given before there is no more room.
                "SELECT DISTINCT {long} || g.s FROM a LEFT JOIN g{N} ON g.k = a.k",
                "SELECT DISTINCT {long} || g.s FROM a CROSS JOIN g{N} ON g.k = a.k LIMIT 25 OFFSET 2",
                "SELECT a.k, group_concat({long} || g.s) FROM a CROSS JOIN g{N} ON g.k = a.k GROUP BY a.k ORDER BY 1",
                // The index has all that is needed.
                "SELECT a.id, {long} || g.id FROM a CROSS JOIN g{N} ON g.k = a.k ORDER BY g.id, a.id",
                "SELECT DISTINCT {long} || w.id FROM a LEFT JOIN w{N} ON w.k = a.k",
                "SELECT a.id, {long} || w.id FROM a CROSS JOIN w{N} ON w.k = a.k ORDER BY w.id, a.id",
                "SELECT a.id, {long} || w.s FROM a CROSS JOIN w{N} ON w.k = a.k ORDER BY w.s, a.id",
                // After a few rows from the index, all rows of the table are read for another row of `a`.
                "SELECT a.id, {long} || hot.s FROM a CROSS JOIN hot{N} ON hot.k = a.k AND (a.id = 3 OR hot.id < 40) ORDER BY hot.s, a.id",
                "SELECT a.id, {long} || hot.s FROM a CROSS JOIN hot{N} ON hot.k = a.k AND hot.id > 3 AND (a.id = 3 OR hot.id < 40) ORDER BY hot.id, a.id",
                "SELECT a.id, {long} || hot.id FROM a CROSS JOIN hot{N} ON hot.k = a.k AND (a.id = 3 OR hot.id < 40) ORDER BY hot.id, a.id",
                "SELECT a.id, {long} || hotw.s FROM a CROSS JOIN hotw{N} ON hotw.k = a.k AND (a.id = 3 OR hotw.id < 40) ORDER BY hotw.s, a.id",
                "SELECT a.id, {long} || hotw.id FROM a CROSS JOIN hotw{N} ON hotw.k = a.k AND (a.id = 3 OR hotw.id < 40) ORDER BY hotw.id, a.id",
                "SELECT DISTINCT {long} || hotw.id FROM a LEFT JOIN hotw{N} ON hotw.k = a.k AND (a.id = 3 OR hotw.id < 40)",
            }) |form| {
                const long = try std.mem.replaceOwned(u8, arena, form, "{long}", "'" ++ @as([4000]u8, @splat('y')) ++ "'");
                const sql = try std.mem.replaceOwned(u8, arena, long, "{N}", "");
                const without = try std.mem.replaceOwned(u8, arena, long, "{N}", " NOT INDEXED");
                errdefer std.debug.print("sql: {s}\n", .{form});
                for ([_]usize{ 1024, 16 * 1024, 48 * 1024, 1024 * 1024 }) |max_held| {
                    errdefer std.debug.print("max_held: {d}\n", .{max_held});
                    var steady = steadyAllocator();
                    const db: *azito.Database = try .open(steady.allocator(), opened.file, .{ .max_held = max_held });
                    defer db.close();
                    const expected = try answer(arena, db, without);
                    const outcome = try answer(arena, db, sql);
                    try testing.expectEqual(expected.refusal, outcome.refusal);
                    try testing.expectEqualDeep(expected.rows, outcome.rows);
                    if (outcome.refusal) |err| {
                        try testing.expectEqual(error.TooBig, err);
                        continue;
                    }
                    try testing.expect(outcome.rows.len > 0);
                    // Only with what the other rows add, there is room for so much. So the whole table was read after all.
                    const with_room = try countPagesOf(&opened, sql, .{ .max_held = 1 << 30 });
                    retried += @intFromBool(try countPagesOf(&opened, sql, .{ .max_held = max_held }) > with_room);
                }
                _ = try compare(arena, space, sqlite3, "kept-joins.db", opened.db, &.{sql}, .any);
            }
            errdefer std.debug.print("retried: {d}\n", .{retried});
            try testing.expect(retried > 10);

            // The cache has room for the tables, but not always for the index. The first row of `a` needs no search, so its row is given before that is known.
            for ([_][]const u8{
                "SELECT a.id, deep.id FROM a LEFT JOIN deep ON deep.a = a.t",
                "SELECT a.id, deep.id FROM a CROSS JOIN deep ON deep.a = a.t",
                "SELECT a.id, deep.a FROM a LEFT JOIN deep ON deep.a = a.t AND deep.id > 9",
            }) |sql| {
                errdefer std.debug.print("sql: {s}\n", .{sql});
                const expected = try answer(arena, opened.db, sql);
                try testing.expect(expected.rows.len > 50);
                const tables_depth = 1 + depth: {
                    var cursor = try (try opened.db.table("deep")).cursor();
                    defer cursor.deinit();
                    try testing.expect(try cursor.first());
                    break :depth cursor.tree.rows.path.depth;
                };
                try testing.expect(tables_depth <= try deepestTree(opened.db, "deep"));
                for (tables_depth..tables_depth + 6) |cache_pages| {
                    errdefer std.debug.print("cache: {d}\n", .{cache_pages});
                    const db: *azito.Database = try .open(testing.allocator, opened.file, .{ .cache_pages = cache_pages });
                    defer db.close();
                    const outcome = try answer(arena, db, sql);
                    try testing.expectEqual(null, outcome.refusal);
                    try testing.expectEqualDeep(expected.rows, outcome.rows);
                }
                _ = try compare(arena, space, sqlite3, "kept-joins.db", opened.db, &.{sql}, .any);
            }

            // The same for the order of the tables. With a `CROSS JOIN`, they are read in the written one. With little room, a statement starts again with that one.
            const pad = "'" ++ @as([4000]u8, @splat('y')) ++ "'";
            var refused: usize = 0;
            var started_again: usize = 0;
            for ([_][]const u8{
                "SELECT a.id, {long} || g.s FROM g {J} a ON g.k = a.k",
                "SELECT a.id, {long} || g.s FROM g {J} a ON g.k = a.k ORDER BY g.id, a.id",
                "SELECT a.id, {long} || g.s FROM g {J} a ON g.k = a.k ORDER BY g.id DESC, a.id DESC LIMIT 12 OFFSET 3",
                "SELECT a.id, {long} || g.s FROM g {J} a ON g.k = a.k ORDER BY g.s, a.id",
                "SELECT DISTINCT {long} || g.s FROM g {J} a ON g.k = a.k",
                "SELECT DISTINCT {long} || a.k FROM g {J} a ON g.k = a.k",
                "SELECT a.k, count({long} || g.s) FROM g {J} a ON g.k = a.k GROUP BY a.k",
                "SELECT {long} || g.id, count(*) FROM g {J} a ON g.k = a.k GROUP BY g.id",
                "SELECT max({long} || g.s) FROM g {J} a ON g.k = a.k",
                "SELECT a.id, {long} || w.s FROM w {J} a ON w.k = a.k",
                "SELECT a.id, g.id, {long} || w.s FROM w {J} g ON w.k = g.id {J} a ON g.id = a.k",
                "SELECT deep.id, deep.a FROM deep {J} a ON deep.a = a.t",
                "SELECT deep.id, deep.a FROM deep {J} a ON deep.a = a.t ORDER BY deep.id, a.id",
                // In the written order, no row of `a` is read, so this condition is not computed.
                "SELECT a.id, g.id FROM g {J} a ON g.k = a.k AND +g.id < 0 AND {long} || {long} || a.id > ''",
                // The rows before the one that is refused are those of the written order too.
                "SELECT a.id, g.id, abs(CASE g.id WHEN 505 THEN -9223372036854775808 END) FROM g {J} a ON g.k = a.k",
                "SELECT a.k, sum(CASE g.id WHEN 505 THEN 'x' LIKE 'x' ESCAPE 'ab' END) FROM g {J} a ON g.k = a.k GROUP BY a.k",
                "SELECT g.id FROM g {J} a ON g.k = a.k LIMIT 'x'",
                // This sum is too large only if the rows come in the written order, and then only if they do not.
                "SELECT sum(CASE g.id * 10 + a.id WHEN 13 THEN 9223372036854775807 WHEN 24 THEN 1 WHEN 52 THEN -10 END) FROM g {J} a ON g.k = a.k",
                "SELECT sum(CASE g.id * 10 + a.id WHEN 13 THEN 1 WHEN 24 THEN -10 WHEN 52 THEN 9223372036854775807 END) FROM g {J} a ON g.k = a.k",
            }) |form| {
                const long = try std.mem.replaceOwned(u8, arena, form, "{long}", pad);
                const sql = try std.mem.replaceOwned(u8, arena, long, "{J}", "JOIN");
                const in_written_order = try std.mem.replaceOwned(u8, arena, long, "{J}", "CROSS JOIN");
                errdefer std.debug.print("sql: {s}\n", .{form});
                for ([_]azito.Database.Options{
                    .{},                      .{ .max_held = 1024 }, .{ .max_held = 9 * 1024 }, .{ .max_held = 16 * 1024 }, .{ .max_held = 48 * 1024 },
                    .{ .max_held = 1 << 20 }, .{ .cache_pages = 3 }, .{ .cache_pages = 4 },     .{ .cache_pages = 5 },      .{ .cache_pages = 6 },
                    .{ .cache_pages = 7 },    .{ .cache_pages = 8 }, .{ .cache_pages = 9 },     .{ .cache_pages = 10 },
                }) |options| {
                    errdefer std.debug.print("{any}\n", .{options});
                    var steady = steadyAllocator();
                    const db: *azito.Database = try .open(steady.allocator(), opened.file, options);
                    defer db.close();
                    const expected = try answer(arena, db, in_written_order);
                    const statement = try db.prepare(sql);
                    defer statement.deinit();
                    try testing.expect(statement.plan.reordered != null);
                    // The second time, nothing is left of the first one.
                    for (0..2) |_| {
                        const outcome = try collect(arena, if (statement.query()) |rows| rows else |err| switch (err) {
                            error.StatementRunning => |e| return e,
                            else => |e| e,
                        });
                        // What is not read cannot be refused, but nothing else is.
                        if (outcome.refusal == null and expected.refusal != null) {
                            try testing.expect(expected.refusal.? == error.TooBig or expected.refusal.? == error.CacheFull);
                            continue;
                        }
                        try testing.expectEqual(expected.refusal, outcome.refusal);
                        if (outcome.refusal == null) {
                            try testing.expectEqualDeep(try sorted(arena, expected.rows), try sorted(arena, outcome.rows));
                        } else {
                            refused += 1;
                            try testing.expectEqualDeep(expected.rows, outcome.rows);
                            continue;
                        }
                        if (std.mem.find(u8, form, "ORDER BY") != null) try testing.expectEqualDeep(expected.rows, outcome.rows);
                    }
                    if (options.max_held < 1 << 30 and expected.refusal == null) {
                        started_again += @intFromBool(try countPagesOf(&opened, sql, options) > try countPagesOf(&opened, in_written_order, options));
                    }
                }
            }
            errdefer std.debug.print("refused: {d}, started again: {d}\n", .{ refused, started_again });
            try testing.expect(refused > 30);
            try testing.expect(started_again > 5);
        }
    }.run);
}

test "query: a row that an index finds for several rows of another table adds only once to what a statement can hold" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "once.db",
                \\CREATE TABLE a(k);
                \\CREATE TABLE b(id INTEGER PRIMARY KEY, k INT UNIQUE, body TEXT);
                \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 300) INSERT INTO b SELECT i, 1000 - i, printf('%05d', i * 7 % 300) || printf('%.*c', 2000, 'x') FROM n;
                \\CREATE TABLE w(k INT PRIMARY KEY, body TEXT) WITHOUT ROWID;
                \\INSERT INTO w SELECT k, body FROM b;
                \\INSERT INTO a SELECT k FROM b ORDER BY id;
            );
            var opened: Opened = undefined;
            try opened.init(space, "once.db");
            defer opened.deinit();
            const options: azito.Database.Options = .{ .max_held = 16 * 1024 };
            const db: *azito.Database = try .open(testing.allocator, opened.file, options);
            defer db.close();
            for ([_][]const u8{ "a CROSS JOIN b t ON t.k = a.k", "a LEFT JOIN b t ON a.k = t.k", "a CROSS JOIN w t ON t.k = a.k" }) |from| {
                const sql = try std.fmt.allocPrint(arena, "SELECT t.k, body FROM {s} ORDER BY body", .{from});
                errdefer std.debug.print("sql: {s}\n", .{sql});
                try testing.expectEqual(300, try compare(arena, space, sqlite3, "once.db", db, &.{sql}, .same));
                // The rows that were found are enough, so it did not start again. With a small cache, that would read pages again.
                try testing.expectEqual(try countPagesOf(&opened, sql, .{ .cache_pages = 8 }), try countPagesOf(&opened, sql, .{ .cache_pages = 8, .max_held = options.max_held }));
            }
            // The same row again adds nothing.
            for ([_][]const u8{ "b", "w" }) |table| {
                try testing.expectError(error.TooBig, expectNoRefusal(arena, db, try std.fmt.allocPrint(arena, "SELECT t.body || a.k FROM a CROSS JOIN {s} t ON t.k = a.k - a.k + 999 ORDER BY 1", .{table})));
            }
        }
    }.run);
}

test "query: a value of another table that an index would be searched for is refused only if a row needs it" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions compute some parts at other times.
            if (is_old) return;
            try create(arena, space, sqlite3, "joined-indexes.db", joined_indexes ++ "\nCREATE TABLE none(id INTEGER PRIMARY KEY, k INT, y TEXT);\nCREATE INDEX nk ON none(k);");
            var opened: Opened = undefined;
            try opened.init(space, "joined-indexes.db");
            defer opened.deinit();
            const overflow = "abs(-9223372036854775808 + 0 * ";
            for ([_]struct { ?Error, usize, bool, []const u8 }{
                // `{F}` is refused for each row of `a`, and `{S}` only for the second one. The `true` is for those that sqlite3 answers in the same way.
                .{ error.IntegerOverflow, 0, true, "a CROSS JOIN b{N} t ON t.k = {F}" },
                .{ error.IntegerOverflow, 0, true, "a LEFT JOIN b{N} t ON t.k IS {F}" },
                .{ error.IntegerOverflow, 2, true, "a CROSS JOIN b{N} t ON t.k = {S}" },
                .{ error.IntegerOverflow, 2, true, "a LEFT JOIN b{N} t ON t.k = {S}" },
                .{ error.IntegerOverflow, 0, true, "a CROSS JOIN b{N} t ON t.k = a.k AND t.id = t.id AND t.y > " ++ limit_failing },
                // No row gets to the value, and then sqlite3 still computes it for a search.
                .{ null, 0, false, "a CROSS JOIN none{N} t ON t.k = {F}" },
                .{ null, 3, false, "a LEFT JOIN none{N} t ON t.k = {F}" },
                .{ null, 0, false, "a CROSS JOIN b{N} t ON t.id > 9 AND t.k = {F}" },
                .{ null, 3, false, "a LEFT JOIN b{N} t ON t.y = 'x' AND t.k = {F}" },
                .{ null, 2, false, "a CROSS JOIN b{N} t ON +t.id < 3 AND (a.id = 1 OR t.id > 2) AND t.k = {S}" },
                .{ null, 1, false, "a CROSS JOIN b{N} t ON t.k = a.k AND t.y = 'p' || substr({S}, 2)" },
                // After a value that is refused, the next one is looked for again.
                .{ null, 3, false, "a CROSS JOIN b{N} t ON (a.id <> 2 OR t.id > 9) AND t.k = {T}" },
                .{ null, 4, false, "a LEFT JOIN b{N} t ON (a.id <> 2 OR t.id > 9) AND t.k = {T}" },
            }) |case| {
                var form: []const u8 = try std.fmt.allocPrint(arena, "SELECT a.id, t.id FROM {s}", .{case[3]});
                for ([_][2][]const u8{ .{ "{F}", overflow ++ "a.id)" }, .{ "{S}", "CASE a.id WHEN 2 THEN " ++ overflow ++ "a.id) ELSE a.id END" }, .{ "{T}", "CASE a.id WHEN 2 THEN " ++ overflow ++ "a.id) ELSE a.id END" }, .{ "b{N} t", "b t{N}" }, .{ "none{N} t", "none t{N}" } }) |pair| {
                    form = try std.mem.replaceOwned(u8, arena, form, pair[0], pair[1]);
                }
                const sql = try std.mem.replaceOwned(u8, arena, form, "{N}", "");
                errdefer std.debug.print("sql: {s}\n", .{sql});
                const without = try answer(arena, opened.db, try std.mem.replaceOwned(u8, arena, form, "{N}", " NOT INDEXED"));
                const outcome = try answer(arena, opened.db, sql);
                try testing.expectEqual(case[0], outcome.refusal);
                try testing.expectEqual(case[1], outcome.rows.len);
                try testing.expectEqualDeep(without, outcome);
                if (!case[2]) continue;
                var log: Io.Writer.Allocating = .init(arena);
                errdefer std.debug.print("{s}", .{log.written()});
                const expected = try statements.run(arena, space, sqlite3, "joined-indexes.db", &.{.{ .sql = sql, .columns = 2 }}, &log.writer);
                try expectSameAnswer(arena, expected[0].rows, expected[0].refusal, outcome);
                try testing.expectEqual(expected[0].rows.len, outcome.rows.len);
            }
        }
    }.run);
}

test "query: an item of an index without a row is corrupt in a join too" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            // The index of `t` is changed into that of `other`, which has the row 3 too.
            try create(arena, space, sqlite3, "missing-joined.db", schema_tests.allow_schema_changes ++
                \\CREATE TABLE a(x);
                \\INSERT INTO a VALUES ('y'), ('x'), ('y');
                \\CREATE TABLE t(id INTEGER PRIMARY KEY, a, b);
                \\INSERT INTO t(id, a) VALUES (1, 'y'), (2, 'x');
                \\CREATE INDEX ta ON t(a);
                \\CREATE TABLE other(id INTEGER PRIMARY KEY, a);
                \\INSERT INTO other VALUES (1, 'y'), (2, 'x'), (3, 'x');
                \\CREATE INDEX oa ON other(a);
                \\UPDATE sqlite_schema SET rootpage = (SELECT rootpage FROM sqlite_schema WHERE name = 'oa') WHERE name = 'ta';
            );
            var opened: Opened = undefined;
            try opened.init(space, "missing-joined.db");
            defer opened.deinit();
            for ([_]struct { usize, ?Error, []const u8 }{
                .{ 2, error.Corrupt, "SELECT t.id, b FROM a CROSS JOIN t ON t.a = a.x" },
                .{ 2, error.Corrupt, "SELECT t.id, b FROM a LEFT JOIN t ON t.a = a.x" },
                .{ 1, error.Corrupt, "SELECT t.id, b FROM a CROSS JOIN t ON t.a = 'x'" },
                // The row is not needed, or the index is not used.
                .{ 2, null, "SELECT t.id, b FROM a CROSS JOIN t ON t.a = a.x LIMIT 2" },
                .{ 2, null, "SELECT t.id, b FROM a CROSS JOIN t ON t.a = a.x AND a.x = 'y'" },
                .{ 3, null, "SELECT t.id, b FROM a CROSS JOIN t NOT INDEXED ON t.a = a.x" },
                // As in sqlite3, nobody notices it if the table is not needed.
                .{ 4, null, "SELECT t.id FROM a CROSS JOIN t ON t.a = a.x" },
            }) |case| {
                errdefer std.debug.print("sql: {s}\n", .{case[2]});
                const outcome = try answer(arena, opened.db, case[2]);
                try testing.expectEqual(case[1], outcome.refusal);
                try testing.expectEqual(case[0], outcome.rows.len);
            }
        }
    }.run);
}

/// Tables without an index for most of their columns. Some values are equal only after a conversion or for a collation, and only the row 8 of `t` is refused by an `abs`.
const unindexed_tables =
    \\CREATE TABLE a(id INTEGER PRIMARY KEY, k, x TEXT COLLATE NOCASE, n INT);
    \\INSERT INTO a VALUES (1, 1, 'P', 5), (2, 2, 'q ', 5), (3, NULL, NULL, NULL), (4, '1', 'p', 7), (5, 9007199254740993, '1', 7), (6, 9007199254740992.0, '1.0', 1), (7, x'31', 'Zz', 99), (8, 1.0, 'p', 1);
    \\CREATE TABLE t(id INTEGER PRIMARY KEY, v, i INT, r REAL, s TEXT, c TEXT COLLATE NOCASE, bad INT);
    \\INSERT INTO t VALUES (1, 1.0, 1, 1, 'p', 'P', 1), (2, '1', 5, 5, 'P', 'p', 1), (3, NULL, NULL, NULL, NULL, NULL, 1), (4, 9007199254740992.0, 9007199254740992, 9007199254740992, '1', 'zz', 1),
    \\  (5, 9007199254740993, 9007199254740993, 9007199254740993, '1.0', 'q', 1), (6, x'31', 5, 5.5, 'q', 'q ', 1), (7, 1, 1, 1, 'p', 'p', 1), (8, 42, 42, 42, 'never', 'never', -9223372036854775808);
    \\ALTER TABLE t ADD COLUMN later TEXT DEFAULT 'none';
    \\INSERT INTO t VALUES (9, 7, 7, 7, printf('%.*c', 9000, 's'), 'Q', 1, 'some');
    \\CREATE TABLE m(s TEXT COLLATE NOCASE, v, i INT, PRIMARY KEY(s DESC, v)) WITHOUT ROWID;
    \\INSERT INTO m VALUES ('p', 1, 1), ('q', 1.0, 5), ('r', '1', 5), ('zz', 2, 7), ('o', 1, 1);
    \\CREATE INDEX mi ON m(i);
    \\CREATE TABLE d(id INTEGER PRIMARY KEY, k INT, v INT, body TEXT);
    \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 400) INSERT INTO d SELECT i, i % 4, i * 7 % 50, printf('%05d', i) FROM n;
    \\CREATE INDEX dk ON d(k);
    \\CREATE TABLE none(v, s TEXT, bad INT);
;

/// What follows `FROM`, for `a` and a table whose rows no index finds for a row of `a`. `{J}` is the join, and `{N}` is the place of a `NOT INDEXED`.
const unindexed_joins = [_][]const u8{
    // Conversions and collations. NULL is equal to NULL only for `IS`.
    "a {J} t{N} ON t.v = a.k",
    "a {J} t{N} ON a.k IS t.v",
    "a {J} t{N} ON t.i = a.k",
    "a {J} t{N} ON t.r = a.k",
    "a {J} t{N} ON t.r IS a.n",
    "a {J} t{N} ON a.n = t.v",
    "a {J} t{N} ON t.v = a.x",
    "a {J} t{N} ON t.s = a.x",
    "a {J} t{N} ON a.x = t.s",
    "a {J} t{N} ON t.c = a.x",
    "a {J} t{N} ON t.c = a.x COLLATE rtrim",
    "a {J} t{N} ON t.s COLLATE nocase IS a.x",
    "a {J} t{N} ON t.s = a.n",
    "a {J} t{N} ON t.s = +a.k",
    "a {J} t{N} ON t.s IS a.k || ''",
    "a {J} t{N} ON t.v = CAST(a.k AS TEXT)",
    "a {J} t{N} ON t.later = a.x || 'x' OR t.later = 'some'",
    "a {J} t{N} ON t.later = substr('none', a.id)",
    "a {J} t{N} ON t.later = substr('some', a.id)",
    // One of these values is in overflow pages.
    "t {J} t z{N} ON z.s = t.s",
    // Several conditions, one of which can be false for each row.
    "a {J} t{N} ON t.i = a.n AND t.c = a.x",
    "a {J} t{N} ON t.i = a.n AND t.r IS a.k",
    "a {J} t{N} ON t.i = a.n AND t.id > a.id",
    "a {J} t{N} ON t.i = a.n AND a.id <> 2 AND t.s LIKE 'p'",
    "a {J} t{N} ON t.i = a.n AND t.i = 5",
    "a {J} t{N} ON t.i = a.n AND t.id BETWEEN 2 AND 6",
    "a {J} t{N} ON t.i = a.n AND t.id IN (1, 2, 7, 99)",
    "a {J} none{N} ON none.v = a.k",
    // Backward, and only the rows that an index finds for a constant, from its items or from the table.
    "a {J} t{N} ON t.v = a.k ORDER BY a.id DESC, t.id DESC",
    "a {J} d{N} ON d.v = a.n AND d.k = 1",
    "a {J} d{N} ON d.v = a.n AND d.k IN (1, 3) AND d.id > 40",
    "a {J} d{N} ON d.v = a.n AND d.k = 1 ORDER BY a.id DESC, d.id DESC",
    // Without rowids.
    "a {J} m{N} ON m.v = a.k",
    "a {J} m{N} ON m.v IS a.k AND m.i = 1",
    "a {J} m{N} ON m.v = a.k AND m.s > 'o'",
    "m {J} t{N} ON t.c = m.s",
    "m {J} m y{N} ON y.v = m.v",
    // The table is started for each row of two others, and looked for with values of both. A row of NULLs comes in between.
    "a {J} m ON m.i = a.n {J} t{N} ON t.i = a.n AND t.c = m.s",
    "a {J} m ON m.i = a.n {J} t{N} ON t.r IS m.i",
    "m {J} a ON a.k = m.v {J} t{N} ON t.v = a.k {J} t z{N} ON z.s = t.s AND z.c = a.x",
};

test "query: a join that neither the rowid nor an index helps with has the answers of sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "unindexed.db", unindexed_tables);
            var opened: Opened = undefined;
            try opened.init(space, "unindexed.db");
            defer opened.deinit();
            var count: usize = 0;
            for (unindexed_joins) |from| for ([_][]const u8{ "CROSS JOIN", "LEFT JOIN" }) |join| for ([_][]const u8{ "*", "a.id" }) |columns| {
                if (columns[0] != '*' and from[0] != 'a') continue;
                const form = try std.fmt.allocPrint(arena, "SELECT {s} FROM {s}", .{ columns, try std.mem.replaceOwned(u8, arena, from, "{J}", join) });
                const sql = try std.mem.replaceOwned(u8, arena, form, "{N}", "");
                errdefer std.debug.print("sql: {s}\n", .{sql});
                const found = try compare(arena, space, sqlite3, "unindexed.db", opened.db, &.{sql}, .any);
                if (join[0] == 'C') count += found;
                // Not even the order of the rows is another one than if the table is read each time.
                const without = try answer(arena, opened.db, try std.mem.replaceOwned(u8, arena, form, "{N}", " NOT INDEXED"));
                try testing.expectEqual(null, without.refusal);
                try testing.expectEqualDeep(without.rows, (try answer(arena, opened.db, sql)).rows);
            };
            try testing.expect(count > 300);
            for ([_]struct { usize, []const u8 }{
                .{ 8, "SELECT a.id, t.id FROM a, t WHERE t.v = a.k ORDER BY a.id, t.id" },
                .{ 8, "SELECT a.id, t.id FROM a LEFT JOIN t ON 1 WHERE t.v = a.k ORDER BY t.id, a.id" },
                .{ 1, "SELECT count(*), sum(t.i), max(t.s) FROM a JOIN t ON t.i = a.n" },
                .{ 3, "SELECT a.n, count(*), group_concat(t.id + 0 * a.id) FROM a CROSS JOIN t ON t.i = a.n GROUP BY a.n ORDER BY a.n" },
                .{ 3, "SELECT DISTINCT t.i FROM a JOIN t ON t.i = a.n ORDER BY 1" },
                .{ 4, "SELECT a.id, t.id FROM a CROSS JOIN t ON t.i = a.n ORDER BY t.s, t.id, a.id LIMIT 4 OFFSET 2" },
            }) |case| {
                errdefer std.debug.print("sql: {s}\n", .{case[1]});
                try testing.expectEqual(case[0], try compare(arena, space, sqlite3, "unindexed.db", opened.db, &.{case[1]}, .same));
            }
        }
    }.run);
}

test "query: beside a comparison without an index, a condition is refused only for a row that it finds" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions compute some parts at other times.
            if (is_old) return;
            try create(arena, space, sqlite3, "unindexed.db", unindexed_tables);
            var opened: Opened = undefined;
            try opened.init(space, "unindexed.db");
            defer opened.deinit();
            const overflow = "abs(-9223372036854775808 + 0 * ";
            for ([_]struct { ?Error, usize, bool, []const u8 }{
                // The row 8 of `t` is the only one that is refused, and no row of `a` finds it. The `true` is for those that sqlite3 answers in the same way.
                .{ null, 8, true, "a CROSS JOIN t ON abs(t.bad + 0 * a.id) > 0 AND t.v = a.k" },
                .{ null, 8, true, "a CROSS JOIN t ON t.v = a.k AND abs(t.bad + 0 * a.id) > 0" },
                .{ null, 10, true, "a LEFT JOIN t ON abs(t.bad + 0 * a.id) > 0 AND t.v = a.k" },
                // For a condition on `t` alone, sqlite3 computes it for every row, because it makes an index for only some of them.
                .{ null, 8, false, "a CROSS JOIN t ON abs(t.bad) > 0 AND t.v = a.k" },
                // A row that is found, the first time and later.
                .{ error.IntegerOverflow, 0, true, "a CROSS JOIN t ON abs(t.bad + 0 * a.id) > 0 AND t.v = a.id + 41" },
                .{ error.IntegerOverflow, 1, true, "a CROSS JOIN t ON abs(t.bad + 0 * a.id) > 0 AND t.v = a.id * 7" },
                // The value to look for is refused for the first row of `a`, for a later one, and if that is not needed.
                .{ error.IntegerOverflow, 0, true, "a CROSS JOIN t ON t.v = " ++ overflow ++ "a.id)" },
                .{ error.IntegerOverflow, 2, true, "a CROSS JOIN t ON t.v = CASE a.id WHEN 2 THEN " ++ overflow ++ "a.id) ELSE a.k END" },
                .{ error.IntegerOverflow, 2, true, "a LEFT JOIN t ON t.v = CASE a.id WHEN 2 THEN " ++ overflow ++ "a.id) ELSE a.k END" },
                .{ null, 0, false, "a CROSS JOIN none t ON t.v = " ++ overflow ++ "a.id)" },
                .{ null, 8, false, "a LEFT JOIN none t ON t.v = " ++ overflow ++ "a.id)" },
                .{ null, 6, false, "a CROSS JOIN t ON a.id <> 1 AND t.v = CASE a.id WHEN 1 THEN " ++ overflow ++ "a.id) ELSE a.n END" },
                .{ null, 9, false, "a CROSS JOIN t ON a.id <> 4 AND t.i = CASE a.id WHEN 4 THEN " ++ overflow ++ "a.id) ELSE a.n END" },
            }) |case| {
                const sql = try std.fmt.allocPrint(arena, "SELECT a.id, t.v FROM {s}", .{case[3]});
                errdefer std.debug.print("sql: {s}\n", .{sql});
                // It does not depend on whether the rows can be kept.
                for ([_]usize{ 1, 600, 2000, 1 << 30 }) |max_held| {
                    const db: *azito.Database = try .open(testing.allocator, opened.file, .{ .max_held = max_held });
                    defer db.close();
                    const outcome = try answer(arena, db, sql);
                    errdefer std.debug.print("max_held {d}: {any}\n", .{ max_held, outcome });
                    try testing.expectEqual(case[0], outcome.refusal);
                    try testing.expectEqual(case[1], outcome.rows.len);
                    if (!case[2]) continue;
                    var log: Io.Writer.Allocating = .init(arena);
                    errdefer std.debug.print("{s}", .{log.written()});
                    const expected = try statements.run(arena, space, sqlite3, "unindexed.db", &.{.{ .sql = sql, .columns = 2 }}, &log.writer);
                    try expectSameAnswer(arena, expected[0].rows, expected[0].refusal, outcome);
                    try testing.expectEqual(expected[0].rows.len, outcome.rows.len);
                }
            }
        }
    }.run);
}

test "query: the rows that are kept for a join are never the reason to refuse it" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "unindexed.db", "PRAGMA page_size = 512;\n" ++ unindexed_tables);
            var opened: Opened = undefined;
            try opened.init(space, "unindexed.db");
            defer opened.deinit();
            var retried: usize = 0;
            var refused: usize = 0;
            const long = "'" ++ @as([1500]u8, @splat('y')) ++ "'";
            for ([_][]const u8{
                "SELECT * FROM a {J} t{N} ON t.v = a.k",
                "SELECT * FROM a {J} t{N} ON t.i = a.n AND a.id < 9",
                "SELECT t.id, a.id, {long} || t.v FROM a {J} t{N} ON t.v IS a.k ORDER BY t.s, t.id, a.id",
                // Some rows were given before there is no more room.
                "SELECT DISTINCT {long} || t.id FROM a {J} t{N} ON t.v IS a.k",
                "SELECT DISTINCT {long} || d.id FROM a {J} d{N} ON d.v = a.n",
                "SELECT DISTINCT {long} || d.id FROM a {J} d{N} ON d.v = a.n LIMIT 20 OFFSET 3",
                "SELECT a.id, d.id, {long} || d.body FROM a {J} d{N} ON d.v = a.n ORDER BY d.body, a.id",
                "SELECT a.id, d.id, {long} || d.v FROM a {J} d{N} ON d.v = a.n AND d.k = 1 ORDER BY d.v, d.id, a.id",
                "SELECT d.v, group_concat({long} || d.id) FROM a {J} d{N} ON d.v = a.n GROUP BY d.v ORDER BY 1",
                "SELECT m.i, {long} || a.id FROM a {J} m{N} ON m.v = a.k ORDER BY m.i, a.id",
                // The value to look for is long too. If no row of `a` finds one, all rows of the table still add to the limit.
                "SELECT a.id, t.id FROM a {J} t{N} ON t.s = {long} || a.id",
                "SELECT a.id, {long} || a.id FROM a {J} d{N} ON d.v = a.n + NULL ORDER BY a.id + 0, d.id",
                "SELECT a.id, {long} || d.body, t.id FROM a {J} t{N} ON t.v = a.k {J} d{N} ON d.v = t.i ORDER BY d.body, a.id, t.id",
            }) |form| for ([_][]const u8{ "CROSS JOIN", "LEFT JOIN" }) |join| {
                const text = try std.mem.replaceOwned(u8, arena, try std.mem.replaceOwned(u8, arena, form, "{long}", long), "{J}", join);
                const sql = try std.mem.replaceOwned(u8, arena, text, "{N}", "");
                const without = try std.mem.replaceOwned(u8, arena, text, "{N}", " NOT INDEXED");
                errdefer std.debug.print("sql: {s}, {s}\n", .{ form, join });
                for ([_]azito.Database.Options{
                    .{ .max_held = 8 * 1024 },  .{ .max_held = 20 * 1024 }, .{ .max_held = 1 }, .{ .max_held = 512 },  .{ .max_held = 2 * 1024 }, .{ .max_held = 5 * 1024 }, .{ .max_held = 12 * 1024 }, .{ .max_held = 32 * 1024 },
                    .{ .max_held = 64 * 1024 }, .{ .max_held = 1 << 20 },   .{},                .{ .cache_pages = 2 }, .{ .cache_pages = 3 },     .{ .cache_pages = 4 },     .{ .cache_pages = 5 },      .{ .cache_pages = 6 },
                }) |options| {
                    errdefer std.debug.print("{any}\n", .{options});
                    var steady = steadyAllocator();
                    const db: *azito.Database = try .open(steady.allocator(), opened.file, options);
                    defer db.close();
                    const expected = try answer(arena, db, without);
                    const statement = try db.prepare(sql);
                    defer statement.deinit();
                    // The second time, nothing is left of the first one.
                    for (0..2) |_| {
                        const outcome = try collect(arena, if (statement.query()) |rows| rows else |err| switch (err) {
                            error.StatementRunning => |e| return e,
                            else => |e| e,
                        });
                        if (expected.refusal) |err| {
                            try testing.expect(err == error.TooBig or err == error.CacheFull);
                            refused += 1;
                            // What is not read or computed cannot be refused.
                            if (outcome.refusal == null) continue;
                        }
                        try testing.expectEqual(expected.refusal, outcome.refusal);
                        try testing.expectEqualDeep(expected.rows, outcome.rows);
                    }
                    if (expected.refusal == null and options.max_held < 1 << 30) {
                        const with_room = try countPagesOf(&opened, sql, .{ .max_held = 1 << 30, .cache_pages = 8 });
                        retried += @intFromBool(try countPagesOf(&opened, sql, .{ .max_held = options.max_held, .cache_pages = 8 }) > with_room);
                    }
                }
                _ = try compare(arena, space, sqlite3, "unindexed.db", opened.db, &.{sql}, .any);
            };
            errdefer std.debug.print("retried: {d}, refused: {d}\n", .{ retried, refused });
            try testing.expect(retried > 10);
            try testing.expect(refused > 20);

            // The same if another order of the tables was tried before. With a `CROSS JOIN`, they are read in the written one.
            for ([_][]const u8{
                "SELECT d.id, a.id, t.id, {long} || d.body FROM d {J} a ON d.k = a.n + 0 * d.k {J} t ON t.v = a.k",
                "SELECT d.id, a.id, t.id, {long} || d.body FROM d {J} a ON d.k = a.k {J} t ON t.v = a.k ORDER BY d.id, a.id, t.id",
                "SELECT d.id, a.id, t.id, {long} || d.body FROM d {J} a ON d.k = a.k {J} t ON t.v = a.k",
            }) |form| {
                const text = try std.mem.replaceOwned(u8, arena, form, "{long}", long);
                const sql = try std.mem.replaceOwned(u8, arena, text, "{J}", "JOIN");
                const written = try std.mem.replaceOwned(u8, arena, text, "{J}", "CROSS JOIN");
                errdefer std.debug.print("sql: {s}\n", .{form});
                const expected = try sorted(arena, (try answer(arena, opened.db, written)).rows);
                try testing.expect(expected.len > 0);
                for ([_]usize{ 1700, 4 * 1024, 16 * 1024, 64 * 1024, 1 << 20, 1 << 30 }) |max_held| {
                    errdefer std.debug.print("max_held: {d}\n", .{max_held});
                    const db: *azito.Database = try .open(testing.allocator, opened.file, .{ .max_held = max_held });
                    defer db.close();
                    const in_written_order = try answer(arena, db, written);
                    const outcome = try answer(arena, db, sql);
                    try testing.expectEqual(in_written_order.refusal, outcome.refusal);
                    if (outcome.refusal == null) try testing.expectEqualDeep(expected, try sorted(arena, outcome.rows));
                }
            }
        }
    }.run);
}

test "query: a prepared join keeps the rows anew each time it runs" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "live-unindexed.db", unindexed_tables);
            var opened: Opened = undefined;
            try opened.init(space, "live-unindexed.db");
            defer opened.deinit();
            const sql = "SELECT a.id, t.id, t.s FROM a LEFT JOIN t ON t.i = a.n + ?1 LIMIT ?2";
            const statement = try opened.db.prepare(sql);
            defer statement.deinit();
            for ([_][]const u8{ "SELECT 1", "UPDATE t SET i = 5 WHERE id IN (1, 9)", "DELETE FROM t WHERE id = 2" }) |change| {
                const result = try sqlite3.run(space, "live-unindexed.db", &.{change}, .{});
                defer result.deinit(space.gpa);
                try testing.expect(result.term.success());
                // With a limit, it can end before every row of `t` was read, and then it starts again with another value.
                for ([_][2]i64{ .{ 0, 1 }, .{ 0, -1 }, .{ 2, 1 }, .{ 2, 4 }, .{ -4, -1 }, .{ 0, 2 }, .{ 0, -1 } }) |values| {
                    for (values, 1..) |value, number| try statement.bind(number, .{ .integer = value });
                    const outcome = try collect(arena, try statement.query());
                    const text = try std.fmt.allocPrint(arena, "SELECT a.id, t.id, t.s FROM a LEFT JOIN t ON t.i = a.n + {d} LIMIT {d}", .{ values[0], values[1] });
                    errdefer std.debug.print("sql: {s}\n", .{text});
                    try testing.expectEqualDeep(try answer(arena, opened.db, try std.mem.replaceOwned(u8, arena, text, "JOIN t ", "JOIN t NOT INDEXED ")), outcome);
                    // Which ones of the equal rows come first is open in sqlite3.
                    if (values[1] < 0) _ = try compare(arena, space, sqlite3, "live-unindexed.db", opened.db, &.{text}, .any);
                }
            }
        }
    }.run);
}

const ordered_tables =
    \\CREATE TABLE t(id INTEGER PRIMARY KEY, x, c TEXT COLLATE NOCASE, r REAL);
    \\INSERT INTO t VALUES (-4, x'00', 'b', 2), (1, 'b', 'B', NULL), (2, 'a', 'a', -1.5), (3, NULL, 'C', 2), (5, 7, 'A ', 1e300);
    \\CREATE TABLE k(v, a TEXT, b INT, PRIMARY KEY(b, a)) WITHOUT ROWID;
    \\INSERT INTO k VALUES (1, 'x', 2), ('two', 'y', 1), (NULL, 'z', 1);
    \\CREATE TABLE empty(a);
    \\CREATE TABLE third(id INTEGER PRIMARY KEY, a, b);
    \\INSERT INTO third VALUES (1, 1, 5), (2, 2, 4), (3, -9223372036854775808, 3), (4, 4, 2), (5, 5, 1);
;

test "query: ORDER BY has the answers of sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "ordered.db", ordered_tables);
            var opened: Opened = undefined;
            try opened.init(space, "ordered.db");
            defer opened.deinit();
            const known = [_]struct { []const u8, []const i64 }{
                // NULL, numbers, text, and blobs.
                .{ "ORDER BY x, id", &.{ 3, 5, 2, 1, -4 } },
                .{ "ORDER BY x DESC, id", &.{ -4, 1, 2, 5, 3 } },
                .{ "ORDER BY x DESC NULLS FIRST, id", &.{ 3, -4, 1, 2, 5 } },
                .{ "ORDER BY x ASC NULLS LAST, id", &.{ 5, 2, 1, -4, 3 } },
                // The collation of the column, unless another one is written.
                .{ "ORDER BY c, id", &.{ 2, 5, -4, 1, 3 } },
                .{ "ORDER BY c COLLATE BINARY, id", &.{ 5, 1, 3, 2, -4 } },
                .{ "ORDER BY c COLLATE rtrim DESC, id", &.{ -4, 2, 3, 1, 5 } },
                .{ "ORDER BY +c, id DESC", &.{ 2, 5, 1, -4, 3 } },
                .{ "ORDER BY c || '', id", &.{ 5, 1, 3, 2, -4 } },
                // Expressions, names, and numbers of columns.
                .{ "ORDER BY abs(id), id", &.{ 1, 2, 3, -4, 5 } },
                .{ "ORDER BY 2 DESC, 1", &.{ 5, -4, 3, 2, 1 } },
                .{ "ORDER BY z NULLS LAST, 1 DESC", &.{ 2, 3, -4, 5, 1 } },
                .{ "ORDER BY z + 0 IS NULL DESC, id", &.{ 1, -4, 2, 3, 5 } },
                .{ "ORDER BY 1 + 1, id DESC", &.{ 5, 3, 2, 1, -4 } },
                .{ "ORDER BY id", &.{ -4, 1, 2, 3, 5 } },
                .{ "ORDER BY rowid DESC", &.{ 5, 3, 2, 1, -4 } },
                .{ "ORDER BY -id", &.{ 5, 3, 2, 1, -4 } },
                .{ "WHERE r > 0 ORDER BY c DESC, id", &.{ 3, -4, 5 } },
                .{ "ORDER BY x, id LIMIT 2", &.{ 3, 5 } },
                .{ "ORDER BY x, id LIMIT 2 OFFSET 2", &.{ 2, 1 } },
                .{ "ORDER BY x, id LIMIT 9 OFFSET 4", &.{-4} },
                .{ "ORDER BY x, id LIMIT -1 OFFSET 3", &.{ 1, -4 } },
                .{ "ORDER BY x, id LIMIT 0", &.{} },
                .{ "ORDER BY id DESC LIMIT 1, 2", &.{ 3, 2 } },
                .{ "ORDER BY x, id LIMIT 9223372036854775807 OFFSET 1", &.{ 5, 2, 1, -4 } },
            };
            var sources: std.ArrayList([]const u8) = .empty;
            for (known) |case| {
                const sql = try std.fmt.allocPrint(arena, "SELECT id, r AS z, * FROM t {s}", .{case[0]});
                errdefer std.debug.print("sql: {s}\n", .{sql});
                try sources.append(arena, sql);
                const outcome = try answer(arena, opened.db, sql);
                try testing.expectEqual(null, outcome.refusal);
                try testing.expectEqual(case[1].len, outcome.rows.len);
                for (case[1], outcome.rows) |id, row| try testing.expectEqual(id, row[0].integer);
            }
            try sources.appendSlice(arena, &.{
                "SELECT * FROM k ORDER BY a DESC",       "SELECT a FROM k ORDER BY b, a",                      "SELECT a FROM k ORDER BY b DESC, a DESC LIMIT 2", "SELECT v FROM k ORDER BY v NULLS LAST",
                "SELECT a FROM empty ORDER BY a",        "SELECT 1 AS n ORDER BY n DESC LIMIT 1",              "SELECT -id AS id FROM t ORDER BY id",             "SELECT -id AS id FROM t ORDER BY id + 0",
                "SELECT -id AS id FROM t ORDER BY t.id", "SELECT c COLLATE binary AS z FROM t ORDER BY z, id",
            });
            _ = try compare(arena, space, sqlite3, "ordered.db", opened.db, sources.items, .same);
        }
    }.run);
}

test "query: an ORDER BY, min, or max in the order of an index has the answers of sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions can give other answers to some of these.
            if (is_old) return;
            try create(arena, space, sqlite3, "index-order.db", indexed_tables ++ "\nDROP TABLE w;\n" ++ keyed_tables);
            var opened: Opened = undefined;
            try opened.init(space, "index-order.db");
            defer opened.deinit();
            var ordered: std.ArrayList([]const u8) = .empty;
            // A table, the columns of the result, conditions, and the terms, which leave only one order.
            for ([_]struct { []const u8, []const []const u8, []const []const u8, []const []const u8 }{
                .{ "t", &.{ "id, n", "*" }, &.{ "1", "n > 4", "n IN (7, 5, 'abc')", "n = 5", "n IS NULL", "id > 2 AND n = 5" }, &.{ "n, id", "n DESC, id DESC", "n, id DESC", "n DESC NULLS FIRST, id DESC" } },
                .{ "t", &.{ "s, id", "*" }, &.{ "1", "s >= '5'" }, &.{ "s, id", "s DESC, id DESC", "s COLLATE nocase, id" } },
                .{ "t", &.{ "c, id", "*" }, &.{ "1", "c = 'ab'", "c > 'a'", "c < 'b' COLLATE BINARY" }, &.{ "c, id", "c DESC, id DESC", "c DESC, id", "c COLLATE BINARY, id", "c COLLATE BINARY DESC, id DESC" } },
                .{ "t", &.{ "r, typeof(r), id", "*" }, &.{ "1", "r >= 1", "r IS NULL" }, &.{ "r, id", "r DESC, id DESC" } },
                .{ "t", &.{ "v, id", "*" }, &.{ "1", "v > 5", "v IN ('5', x'35', 5)" }, &.{ "v, id", "v DESC, id DESC", "+v, id" } },
                .{ "p", &.{ "a, b, d, id", "*" }, &.{ "1", "a = 1", "a > 1", "a IN (2, 1)", "a IS NULL", "a = 1 AND b > 'x'", "b = 'x'", "d IS NOT NULL" }, &.{ "a, b DESC, d, id", "a DESC, b, d DESC, id DESC", "a, b, id", "a NULLS LAST, b DESC, id", "b, d DESC, id DESC", "b DESC, a, d, id", "a, a, b DESC, d, id" } },
                .{ "u", &.{ "b, a, rowid", "c, later" }, &.{ "1", "b = 'x'", "b > 'x'" }, &.{ "b, a DESC, rowid", "b DESC, a, rowid DESC", "b, a, rowid" } },
                .{ "u", &.{ "later, rowid", "b" }, &.{ "1", "later = 7" }, &.{ "later, rowid", "later DESC, rowid DESC" } },
                // Neither an index with a `WHERE` nor one with an expression can give all rows in order.
                .{ "odd", &.{ "a, id", "*" }, &.{ "1", "b = 'x'" }, &.{ "a, id", "b COLLATE nocase, a, id", "length(b), id" } },
                .{ "m", &.{ "n, id", "*" }, &.{ "1", "n = 5", "n > 4" }, &.{ "n, id", "n DESC, id DESC", "n, id DESC", "id DESC" } },
                .{ "m", &.{ "s, n, id", "r" }, &.{ "1", "s = '5'" }, &.{ "s, n DESC, id", "s DESC, n, id DESC" } },
                .{ "m", &.{ "c, id", "later" }, &.{ "1", "c = 'AB'" }, &.{ "c DESC, id", "c, id DESC", "c COLLATE BINARY, id" } },
                .{ "q", &.{ "c, b", "*" }, &.{ "1", "c = 1", "c < 3", "a = 2" }, &.{ "c DESC, b COLLATE RTRIM, b", "c, b COLLATE RTRIM DESC, b DESC", "c DESC, b COLLATE RTRIM, b, d", "a, c, b COLLATE BINARY" } },
            }) |case| for (case[1]) |columns| for (case[2]) |condition| for (case[3]) |terms| for ([_][]const u8{ "", " LIMIT 3", " LIMIT 2 OFFSET 2", " LIMIT -1 OFFSET 1", " LIMIT 100" }) |limit| {
                try ordered.append(arena, try std.fmt.allocPrint(arena, "SELECT {s} FROM {s} WHERE {s} ORDER BY {s}{s}", .{ columns, case[0], condition, terms, limit }));
            };
            // These terms leave some rows open, but not what is given of them.
            for ([_][]const u8{ "a, b FROM p ORDER BY a, b DESC", "a, b FROM p ORDER BY a DESC, b", "a, b FROM p ORDER BY a, b", "a FROM p ORDER BY a NULLS LAST, b DESC", "n FROM t ORDER BY n DESC", "a FROM q ORDER BY a DESC" }) |rest| for ([_][]const u8{ "", "DISTINCT " }) |distinct| for ([_][]const u8{ "", " LIMIT 4", " LIMIT 2 OFFSET 1" }) |limit| {
                // Which row of several with the same `a` is given would decide where it comes.
                if (distinct.len > 0 and std.mem.startsWith(u8, rest, "a FROM p")) continue;
                try ordered.append(arena, try std.fmt.allocPrint(arena, "SELECT {s}{s}{s}", .{ distinct, rest, limit }));
            };
            for ([_]struct { []const u8, []const []const u8, []const []const u8 }{
                .{ "t", &.{ "n", "s", "r", "v", "c COLLATE BINARY", "+n" }, &.{ "1", "n = 5", "n IS NULL", "n > 5", "id > 3", "id = 2", "id IN (2, 3)", "s > 'a'", "0", "r IS NULL" } },
                .{ "t", &.{"c"}, &.{ "1", "c > 'ab'", "n IS NULL" } },
                .{ "p", &.{ "a", "b", "d", "id" }, &.{ "1", "a = 1", "a > 1", "a = 1 AND b = 'y'", "a = 1 AND b IN ('x', 'y')", "a IS NULL", "a IS NULL AND b IS NULL", "a IN (3, 1)", "a = 2 AND b = 'y'", "a = 7", "d > 60" } },
                .{ "m", &.{ "n", "s", "id", "r", "later" }, &.{ "1", "n = 5", "id > 5", "s = '5'", "n = 5 AND id > 4" } },
                .{ "q", &.{ "c", "a", "b", "d" }, &.{ "1", "c = 1", "a = 1", "c > 2" } },
            }) |case| for (case[1]) |column| for (case[2]) |condition| {
                for ([_][]const u8{ "min({s})", "max({s})", "typeof(min({s})) || 'x'", "max(DISTINCT {s})" }) |form| {
                    const function = try std.mem.replaceOwned(u8, arena, form, "{s}", column);
                    try ordered.append(arena, try std.fmt.allocPrint(arena, "SELECT {s} FROM {s} WHERE {s}", .{ function, case[0], condition }));
                }
                try ordered.append(arena, try std.fmt.allocPrint(arena, "SELECT min({0s}), max({0s}) FROM {1s} WHERE {2s}", .{ column, case[0], condition }));
            };
            const count = try compare(arena, space, sqlite3, "index-order.db", opened.db, ordered.items, .same);
            errdefer std.debug.print("rows: {d}\n", .{count});
            try testing.expect(count > 3000);

            // The NULL at the end of the index is left out, and after a range, the smallest value is not at an end.
            for ([_][]const u8{ "a = 1", "a > 1" }) |condition| {
                const outcome = try answer(arena, opened.db, try std.fmt.allocPrint(arena, "SELECT min(b) FROM p WHERE {s}", .{condition}));
                try testing.expectEqualStrings("x", outcome.rows[0][0].text);
            }
            // Beside a `min` or `max` are the values of a row that has it, also if it is NULL.
            try expectIds(arena, opened.db, &.{2}, "SELECT id, min(n) FROM t WHERE n IS NULL");
            try expectIds(arena, opened.db, &.{2}, "SELECT id, min(n) FROM t WHERE id < 3 AND n IS NULL");
            try expectIds(arena, opened.db, &.{6}, "SELECT id, max(n) FROM t");
            try expectIds(arena, opened.db, &.{8}, "SELECT id, min(n) FROM t");
        }
    }.run);
}

/// Checks that `sql` reads at most this many pages, and has the answer of sqlite3.
fn expectFewPages(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, database: []const u8, opened: *Opened, most: u64, sql: []const u8) !void {
    errdefer std.debug.print("sql: {s}\n", .{sql});
    const pages = try countPages(opened, sql);
    errdefer std.debug.print("{d} pages, and {d} are allowed\n", .{ pages, most });
    try testing.expect(pages <= most);
    _ = try compare(arena, space, sqlite3, database, opened.db, &.{sql}, .same);
}

test "query: in the order of an index, only the pages for the rows that are given are read" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            const database = "large-order.db";
            try create(arena, space, sqlite3, database, large_indexed_table ++
                \\
                \\CREATE TABLE nulls(id INTEGER PRIMARY KEY, a, pad);
                \\INSERT INTO nulls SELECT id, CASE WHEN id > 10000 THEN id END, pad FROM g WHERE id <= 10010;
                \\CREATE INDEX na ON nulls(a);
                \\CREATE TABLE keyed(a INT, b TEXT, pad TEXT, PRIMARY KEY(a, b DESC)) WITHOUT ROWID;
                \\INSERT INTO keyed SELECT k, s, pad FROM g WHERE id <= 20000;
                \\CREATE INDEX kb ON keyed(b);
                \\CREATE TABLE long(id INTEGER PRIMARY KEY, s);
                \\INSERT INTO long SELECT id, s || printf('%01100d', id) FROM g WHERE id <= 3000;
                \\CREATE INDEX ls ON long(s);
            );
            var opened: Opened = undefined;
            try opened.init(space, database);
            defer opened.deinit();
            // All trees have 3 levels or fewer. Each row can be below another interior page, and the next leaf of the index can be needed.
            const depth = 3;
            const three = (depth + 1) + 1 + 3 * (depth - 1);
            for ([_]struct { u64, []const u8 }{
                .{ three, "SELECT id, pad FROM g ORDER BY s LIMIT 3" },
                .{ three, "SELECT id, pad FROM g ORDER BY s DESC LIMIT 3" },
                .{ three, "SELECT id, pad FROM g ORDER BY k DESC, id DESC LIMIT 2 OFFSET 1" },
                .{ three, "SELECT pad FROM g WHERE k = 42 ORDER BY id LIMIT 3" },
                .{ three, "SELECT pad FROM g WHERE k = 42 ORDER BY k, id DESC LIMIT 3" },
                .{ three, "SELECT pad FROM g WHERE s > '00050000' ORDER BY s LIMIT 3" },
                .{ three, "SELECT pad FROM g WHERE s < '00050000' ORDER BY s DESC LIMIT 3" },
                .{ three, "SELECT pad FROM g WHERE k IN (99, 7) ORDER BY k DESC, rowid DESC LIMIT 3" },
                // Of the rows that are left out, only the items are read.
                .{ three + 20, "SELECT pad FROM g WHERE s LIKE '%777' ORDER BY s LIMIT 3" },
                .{ three + 20, "SELECT pad FROM g ORDER BY s LIMIT 3 OFFSET 3000" },
                .{ depth + 1, "SELECT s FROM g ORDER BY s LIMIT 3" },
                .{ depth + 5, "SELECT DISTINCT k FROM g ORDER BY k LIMIT 2" },
                // From one end.
                .{ depth, "SELECT max(s) FROM g" },
                .{ depth + 1, "SELECT min(s) FROM g" },
                .{ 2 * depth, "SELECT max(s), pad FROM g" },
                .{ depth + 1, "SELECT max(k) + 1 FROM g WHERE k < 50" },
                .{ depth + 1, "SELECT min(s) FROM g WHERE s > '00050000' LIMIT 1" },
                .{ 2 * depth + 1, "SELECT min(s) FROM g WHERE s > '00050000' AND k >= 0" },
                .{ depth + 1, "SELECT min(id) FROM g WHERE k = 7" },
                .{ depth + 1, "SELECT max(id) FROM g WHERE k = 7" },
                .{ depth + 2, "SELECT min(a) FROM nulls" },
                .{ 2 * depth + 2, "SELECT min(a), pad FROM nulls" },
                .{ depth, "SELECT max(a) FROM nulls" },
                .{ depth + 1, "SELECT min(a) FROM nulls WHERE a IS NULL" },
                // A `WITHOUT ROWID` table is an index itself, also with `NOT INDEXED`.
                .{ depth + 1, "SELECT * FROM keyed ORDER BY a DESC, b LIMIT 3" },
                .{ depth + 1, "SELECT pad FROM keyed NOT INDEXED ORDER BY a, b DESC LIMIT 3" },
                .{ three, "SELECT pad FROM keyed ORDER BY b LIMIT 3" },
                .{ depth, "SELECT max(a) FROM keyed NOT INDEXED" },
                .{ depth + 1, "SELECT min(b) FROM keyed WHERE a = 5" },
            }) |case| {
                try expectFewPages(arena, space, sqlite3, database, &opened, case[0], case[1]);
            }

            const all_pages = try countPages(&opened, "SELECT pad FROM g NOT INDEXED ORDER BY s");
            try testing.expect(all_pages > 2000);
            // Without a `LIMIT`, an index is read from one end to the other if it has all that is needed. Otherwise, sorting needs fewer pages.
            try testing.expect(try countPages(&opened, "SELECT s, id FROM g ORDER BY s DESC") < all_pages / 2);
            try expectFewPages(arena, space, sqlite3, database, &opened, all_pages / 20, "SELECT s, id FROM g WHERE s > '00097000' ORDER BY s DESC");
            for ([_][]const u8{
                "SELECT pad FROM g ORDER BY s",
                "SELECT pad FROM g ORDER BY s LIMIT -1",
                "SELECT id, pad FROM g ORDER BY k, id LIMIT 90000",
            }) |sql| {
                errdefer std.debug.print("sql: {s}\n", .{sql});
                try testing.expectEqual(all_pages, try countPages(&opened, sql));
            }
            const unchanged = [_][]const u8{
                // Nothing of these is in the order of an index.
                "SELECT pad FROM g NOT INDEXED ORDER BY s LIMIT 3",
                "SELECT pad FROM g ORDER BY s COLLATE nocase LIMIT 3",
                "SELECT pad FROM g ORDER BY k, id DESC LIMIT 3",
                "SELECT pad FROM g ORDER BY k NULLS LAST, id LIMIT 3",
                "SELECT pad FROM g ORDER BY +s LIMIT 3",
                "SELECT max(s) FROM g NOT INDEXED",
                "SELECT max(+s) FROM g",
                "SELECT max(s), min(s) FROM g",
                "SELECT max(s COLLATE nocase) FROM g",
            };
            for (unchanged) |sql| {
                errdefer std.debug.print("sql: {s}\n", .{sql});
                try testing.expectEqual(all_pages, try countPages(&opened, sql));
            }
            try testing.expect(try compare(arena, space, sqlite3, database, opened.db, &unchanged, .same) > unchanged.len);
            // The rows with the value that is looked for are found as before.
            const found = "SELECT pad FROM g WHERE k = 42 ORDER BY k, id";
            try testing.expectEqual(try countPages(&opened, "SELECT pad FROM g WHERE k = 42"), try countPages(&opened, found));

            // Each item of a long value has an overflow page, but the rows have none. Only for a few of them, that does not matter.
            const long_pages = try countPages(&opened, "SELECT s FROM long NOT INDEXED ORDER BY s");
            try expectFewPages(arena, space, sqlite3, database, &opened, long_pages + long_pages / 4, "SELECT s FROM long ORDER BY s");
            try expectFewPages(arena, space, sqlite3, database, &opened, 2 * 20 + depth, "SELECT id, s FROM long ORDER BY s LIMIT 20");

            // If no row is found for a long time, the table is read from its start after all.
            for ([_][]const u8{
                "SELECT id FROM g WHERE pad = 'nope' ORDER BY s LIMIT 3",
                "SELECT id FROM g WHERE pad LIKE '%0099999' ORDER BY s DESC LIMIT 1",
                "SELECT max(s) FROM g WHERE pad LIKE '%0001234'",
            }) |sql| {
                try testing.expect(try countPages(&opened, sql) > all_pages);
                try expectFewPages(arena, space, sqlite3, database, &opened, all_pages + all_pages / 4, sql);
            }
        }
    }.run);
}

test "query: the order of an index is never the reason to refuse a statement or to refuse it for another reason" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            // The index of `deep` has more levels than the table, because only a few of its items fit on an interior page.
            try create(arena, space, sqlite3, "kept-order.db",
                \\PRAGMA page_size = 512;
                \\CREATE TABLE g(id INTEGER PRIMARY KEY, k INT, s TEXT, pad);
                \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 2000) INSERT INTO g SELECT i, i % 100, printf('%08d', i * 7 % 2000), zeroblob(50) FROM n;
                \\CREATE INDEX gk ON g(k);
                \\CREATE INDEX gs ON g(s);
                \\CREATE TABLE deep(id INTEGER PRIMARY KEY, a TEXT, b);
                \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 200) INSERT INTO deep SELECT i, printf('%090d', i * 7 % 200), i FROM n;
                \\CREATE INDEX da ON deep(a);
                \\CREATE TABLE few(id INTEGER PRIMARY KEY, a, b);
                \\INSERT INTO few VALUES (1, 5, 1), (2, 4, 2), (3, 3, -9223372036854775807 - 1), (4, 2, 'xx'), (5, 1, 5);
                \\CREATE INDEX fa ON few(a);
            );
            var opened: Opened = undefined;
            try opened.init(space, "kept-order.db");
            defer opened.deinit();

            // The rows that are not read add nothing to what a statement can hold. Each of these holds more than the others add.
            var retried: usize = 0;
            for ([_][]const u8{
                "SELECT id, {long} || s FROM g ORDER BY s LIMIT 12 OFFSET 3",
                "SELECT id, {long} || s FROM g WHERE k = 5 ORDER BY k, id LIMIT 12",
                "SELECT DISTINCT s, {long} || s FROM g ORDER BY s DESC LIMIT 15 OFFSET 2",
                "SELECT id, {long} || s FROM g WHERE k = 7 ORDER BY k, id DESC LIMIT 12 OFFSET 3",
                "SELECT id, {long} || s FROM g WHERE k > 98 ORDER BY k DESC, id DESC LIMIT 15",
                "SELECT DISTINCT k, id, {long} || id FROM g WHERE k IN (5, 50) ORDER BY k, id LIMIT 14",
                "SELECT s, {long} || s || id FROM g WHERE {long} || s > 'x' ORDER BY s LIMIT 2",
            }) |form| {
                const sql = try std.mem.replaceOwned(u8, arena, form, "{long}", "'" ++ @as([4000]u8, @splat('y')) ++ "'");
                errdefer std.debug.print("sql: {s}\n", .{sql});
                const without = try std.mem.replaceOwned(u8, arena, sql, " FROM g", " FROM g NOT INDEXED");
                const few_pages = try countPages(&opened, sql);
                try testing.expect(few_pages < try countPages(&opened, without));
                for ([_]usize{ 1024, 4096, 16 * 1024, 32 * 1024, 64 * 1024, 1024 * 1024 }) |max_held| {
                    errdefer std.debug.print("max_held: {d}\n", .{max_held});
                    var steady = steadyAllocator();
                    const db: *azito.Database = try .open(steady.allocator(), opened.file, .{ .max_held = max_held });
                    defer db.close();
                    const expected = try answer(arena, db, without);
                    const outcome = try answer(arena, db, sql);
                    // With fewer rows to hold, more can be answered, but never less.
                    if (expected.refusal == null) {
                        try testing.expectEqual(null, outcome.refusal);
                        try testing.expectEqualDeep(expected.rows, outcome.rows);
                        retried += @intFromBool(try countPagesOf(&opened, sql, .{ .max_held = max_held }) > few_pages);
                    } else if (outcome.refusal) |err| try testing.expectEqual(expected.refusal.?, err);
                }
            }
            errdefer std.debug.print("retried: {d}\n", .{retried});
            try testing.expect(retried > 5);

            // The cache has room for the table, but at first not for the index, or not for both.
            var seen_full = false;
            var seen_few = false;
            for (2..12) |cache_pages| for ([_][]const u8{ "SELECT id, b FROM deep{s} ORDER BY a LIMIT 3", "SELECT a FROM deep{s} ORDER BY a DESC", "SELECT max(a), b FROM deep{s}", "SELECT min(a) FROM deep{s}" }) |form| {
                errdefer std.debug.print("cache: {d}, sql: {s}\n", .{ cache_pages, form });
                const sql = try std.mem.replaceOwned(u8, arena, form, "{s}", "");
                const without = try std.mem.replaceOwned(u8, arena, form, "{s}", " NOT INDEXED");
                const db: *azito.Database = try .open(testing.allocator, opened.file, .{ .cache_pages = cache_pages });
                defer db.close();
                const expected = try answer(arena, db, without);
                const outcome = try answer(arena, db, sql);
                try testing.expectEqual(expected.refusal, outcome.refusal);
                try testing.expectEqualDeep(expected.rows, outcome.rows);
                if (expected.refusal != null) continue;
                const pages = try countPagesOf(&opened, sql, .{ .cache_pages = cache_pages });
                if (pages < try countPagesOf(&opened, without, .{ .cache_pages = cache_pages })) seen_few = true else seen_full = true;
            };
            try testing.expect(seen_full and seen_few);

            // The first row that is refused is another one in the order of the index, but the reason is that of the table.
            for ([_]struct { []const u8, ?Error }{
                .{ "SELECT id, abs(b) FROM few ORDER BY a LIMIT 4", error.IntegerOverflow },
                .{ "SELECT id FROM few WHERE CASE WHEN id = 4 THEN 'a' LIKE 'a' ESCAPE b ELSE abs(b) END ORDER BY a LIMIT 4", error.IntegerOverflow },
                .{ "SELECT max(a) FROM few WHERE CASE WHEN id = 4 THEN abs(-9223372036854775807 - id + 3) WHEN id = 1 THEN 'a' LIKE 'a' ESCAPE 'xx' END", error.InvalidEscape },
                .{ "SELECT id FROM few WHERE a > abs(-9223372036854775807 - 1) ORDER BY a LIMIT 1", error.IntegerOverflow },
                .{ "SELECT id FROM few ORDER BY a LIMIT 'x'", error.DatatypeMismatch },
                // No row gets to the value.
                .{ "SELECT id FROM few WHERE a > 9 AND a < abs(-9223372036854775807 - 1) ORDER BY a LIMIT 1", null },
            }) |case| {
                errdefer std.debug.print("sql: {s}\n", .{case[0]});
                const outcome = try answer(arena, opened.db, case[0]);
                const expected = try answer(arena, opened.db, try std.mem.replaceOwned(u8, arena, case[0], " FROM few", " FROM few NOT INDEXED"));
                try testing.expectEqual(case[1], outcome.refusal);
                try testing.expectEqual(case[1], expected.refusal);
                try testing.expectEqual(0, outcome.rows.len);
                try testing.expectEqual(0, expected.rows.len);
            }
            // Nobody notices what is wrong with a row that is not needed.
            try expectIds(arena, opened.db, &.{ 5, 4 }, "SELECT id, abs(b) FROM few ORDER BY a LIMIT 2");
            try expectIds(arena, opened.db, &.{ 2, 1 }, "SELECT id, abs(b) FROM few ORDER BY a LIMIT 2 OFFSET 3");

            // Once all rows are found, the pages are free for other statements.
            const db: *azito.Database = try .open(testing.allocator, opened.file, .{ .cache_pages = 12 });
            defer db.close();
            var open: [4]azito.query.Rows = undefined;
            for (&open, [_][]const u8{ "SELECT id, b FROM deep ORDER BY a LIMIT 3", "SELECT max(a), b FROM deep", "SELECT a FROM deep ORDER BY a LIMIT 9", "SELECT id, b FROM deep ORDER BY a DESC LIMIT 2" }) |*rows, sql| {
                rows.* = try db.query(sql);
                try testing.expect(try rows.next() != null);
            }
            defer for (&open) |*rows| rows.deinit();
            try expectIds(arena, db, &.{200}, "SELECT id, b FROM deep ORDER BY a LIMIT 1");
        }
    }.run);
}

test "query: a statement that starts again without the order of a primary key reads the same table once more" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            // Nearly all pages of the file are leaves with a 2. From the end of the key, these come last, and from its start, they come first.
            try create(arena, space, sqlite3, "again.db",
                \\PRAGMA page_size = 512;
                \\CREATE TABLE w(a INT, b INT, x, PRIMARY KEY(a DESC, b)) WITHOUT ROWID;
                \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 5000) INSERT INTO w SELECT 2, i, 'some' FROM n;
                \\INSERT INTO w SELECT 1, b, x FROM w WHERE b < 4;
            );
            var opened: Opened = undefined;
            try opened.init(space, "again.db");
            defer opened.deinit();
            const pages = try countPages(&opened, "SELECT x FROM w");
            // There is no row, so the values beside the `min` could be those of one with NULL.
            const without_rows = "SELECT min(a), x FROM w WHERE a IN (1, 2) AND x = 'none'";
            try testing.expectEqual(1, try compare(arena, space, sqlite3, "again.db", opened.db, &.{without_rows}, .same));
            const outcome = try answer(arena, opened.db, without_rows);
            try testing.expectEqualDeep(&[_][]const statements.Value{&.{ .null, .null }}, outcome.rows);
            // From the end, fewer rows were read before the ones that are kept, so they do not fit.
            const kept = "SELECT a, b, '" ++ @as([4000]u8, @splat('y')) ++ "' || b FROM w WHERE a IN (1, 2) AND +b BETWEEN 4000 AND 4119 ORDER BY a, b DESC";
            const db: *azito.Database = try .open(testing.allocator, opened.file, .{ .max_held = 16 * 1024 });
            defer db.close();
            try testing.expectEqual(120, try compare(arena, space, sqlite3, "again.db", db, &.{kept}, .same));
            // Both started again. Only a page that is not in the cache any more is read twice.
            for ([_][]const u8{ without_rows, kept }) |sql| {
                errdefer std.debug.print("sql: {s}\n", .{sql});
                try testing.expect(try countPagesOf(&opened, sql, .{ .max_held = 16 * 1024, .cache_pages = 8 }) > pages + pages / 10);
            }
        }
    }.run);
}

test "query: in the order of an index, an item without a row is corrupt if the row is needed" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            // The indexes of `t` and `k` are changed into those of tables that have more rows.
            try create(arena, space, sqlite3, "missing-order.db", schema_tests.allow_schema_changes ++
                \\CREATE TABLE t(id INTEGER PRIMARY KEY, a, b);
                \\INSERT INTO t(id, a) VALUES (1, 'v'), (2, 'w'), (5, 'y');
                \\CREATE INDEX ta ON t(a);
                \\CREATE TABLE other(id INTEGER PRIMARY KEY, a);
                \\INSERT INTO other VALUES (1, 'v'), (2, 'w'), (3, 'x'), (5, 'y');
                \\CREATE INDEX oa ON other(a);
                \\CREATE TABLE k(id TEXT PRIMARY KEY, a, b) WITHOUT ROWID;
                \\INSERT INTO k(id, a) SELECT id, a FROM t;
                \\CREATE INDEX ka ON k(a);
                \\CREATE TABLE more(id TEXT PRIMARY KEY, a) WITHOUT ROWID;
                \\INSERT INTO more SELECT id, a FROM other;
                \\CREATE INDEX ma ON more(a);
                \\UPDATE sqlite_schema SET rootpage = (SELECT rootpage FROM sqlite_schema WHERE name = 'oa') WHERE name = 'ta';
                \\UPDATE sqlite_schema SET rootpage = (SELECT rootpage FROM sqlite_schema WHERE name = 'ma') WHERE name = 'ka';
            );
            var opened: Opened = undefined;
            try opened.init(space, "missing-order.db");
            defer opened.deinit();
            for ([_]struct { []const u8, usize, ?Error }{
                .{ "SELECT id, b FROM {t} ORDER BY a LIMIT 2", 2, null },
                .{ "SELECT id, b FROM {t} ORDER BY a LIMIT 3", 0, error.Corrupt },
                .{ "SELECT id, b FROM {t} ORDER BY a DESC LIMIT 2", 0, error.Corrupt },
                .{ "SELECT max(a), b FROM {t} WHERE a < 'y'", 0, error.Corrupt },
                // The row is not needed.
                .{ "SELECT id, b FROM {t} ORDER BY a LIMIT 1 OFFSET 3", 1, null },
                .{ "SELECT id, a FROM {t} ORDER BY a", 4, null },
                .{ "SELECT max(a) FROM {t} WHERE a < 'y'", 1, null },
            }) |case| for ([_][]const u8{ "t", "k" }) |table| {
                const sql = try std.mem.replaceOwned(u8, arena, case[0], "{t}", table);
                errdefer std.debug.print("sql: {s}\n", .{sql});
                const outcome = try answer(arena, opened.db, sql);
                try testing.expectEqual(case[2], outcome.refusal);
                try testing.expectEqual(case[1], outcome.rows.len);
            };
        }
    }.run);
}

const distinct_tables =
    \\CREATE TABLE t(id INTEGER PRIMARY KEY, n, c TEXT COLLATE NOCASE, r TEXT COLLATE RTRIM, f REAL);
    \\INSERT INTO t VALUES (1, 1, 'b', 'a', 1), (2, 1.0, 'Abc', 'a  ', 2), (3, NULL, NULL, 'A', 1), (4, NULL, 'abc', NULL, -0.0), (5, 2, 'ABC ', 'a ', 0);
    \\INSERT INTO t VALUES (6, '1', 'B', '', NULL), (7, x'31', 'é', '  ', NULL), (8, 9007199254740993, 'É', NULL, 9e999), (9, 9007199254740992.0, 'abc', 'A ', 9e999);
    \\CREATE TABLE k(v, a TEXT, b INT, PRIMARY KEY(b, a)) WITHOUT ROWID;
    \\INSERT INTO k VALUES (1, 'x', 2), ('two', 'y', 1), (NULL, 'z', 1), (1.0, 'x', 1);
    \\CREATE TABLE empty(a);
    \\CREATE TABLE third(id INTEGER PRIMARY KEY, a, b);
    \\INSERT INTO third VALUES (1, 1, 5), (2, 1, 4), (3, 2, 2), (4, -9223372036854775808, 3), (5, 5, 1);
;

test "query: DISTINCT has the answers of sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "distinct.db", distinct_tables);
            var opened: Opened = undefined;
            try opened.init(space, "distinct.db");
            defer opened.deinit();
            // sqlite3 promises no order for these, so only the set of rows is compared. The number is how many there are.
            const unordered = [_]struct { []const u8, usize }{
                .{ "SELECT DISTINCT n FROM t", 7 },
                .{ "SELECT DISTINCT c FROM t", 6 },
                .{ "SELECT DISTINCT r FROM t", 4 },
                .{ "SELECT DISTINCT f FROM t", 5 },
                .{ "SELECT DISTINCT f + 0, typeof(f) FROM t", 5 },
                // A COLLATE, and expressions with and without the collation of the column.
                .{ "SELECT DISTINCT c COLLATE binary FROM t", 8 },
                .{ "SELECT DISTINCT c COLLATE rtrim AS z FROM t", 8 },
                .{ "SELECT DISTINCT +c, CAST(c AS TEXT) FROM t", 6 },
                .{ "SELECT DISTINCT c || '' FROM t", 8 },
                .{ "SELECT DISTINCT (c COLLATE nocase) || '' FROM t", 6 },
                .{ "SELECT DISTINCT r COLLATE nocase FROM t", 6 },
                .{ "SELECT DISTINCT typeof(n) FROM t", 5 },
                .{ "SELECT DISTINCT n IS NULL, c IS NULL FROM t", 3 },
                .{ "SELECT DISTINCT c, n FROM t WHERE id < 5", 4 },
                .{ "SELECT DISTINCT n FROM t WHERE c = 'abc'", 3 },
                .{ "SELECT DISTINCT 1 FROM t", 1 },
                .{ "SELECT DISTINCT * FROM t", 9 },
                .{ "SELECT DISTINCT b FROM k", 2 },
                .{ "SELECT DISTINCT v FROM k", 3 },
                .{ "SELECT DISTINCT a FROM empty", 0 },
                .{ "SELECT DISTINCT 1, NULL", 1 },
                .{ "SELECT DISTINCT 1 WHERE 0", 0 },
                .{ "SELECT ALL n FROM t", 9 },
            };
            var sources: std.ArrayList([]const u8) = .empty;
            for (unordered) |case| {
                errdefer std.debug.print("sql: {s}\n", .{case[0]});
                try sources.append(arena, case[0]);
                const outcome = try answer(arena, opened.db, case[0]);
                try testing.expectEqual(null, outcome.refusal);
                try testing.expectEqual(case[1], outcome.rows.len);
            }
            _ = try compare(arena, space, sqlite3, "distinct.db", opened.db, sources.items, .any);

            const ordered = [_]struct { []const u8, usize }{
                .{ "SELECT DISTINCT n FROM t ORDER BY n", 7 },
                .{ "SELECT DISTINCT c FROM t ORDER BY 1", 6 },
                .{ "SELECT DISTINCT c FROM t ORDER BY c DESC", 6 },
                .{ "SELECT DISTINCT c AS z FROM t ORDER BY z COLLATE binary", 6 },
                .{ "SELECT DISTINCT r, n IS NULL FROM t ORDER BY 2, 1 DESC NULLS FIRST", 6 },
                // The place comes from the first of the rows that are the same.
                .{ "SELECT DISTINCT c FROM t ORDER BY -id", 6 },
                .{ "SELECT DISTINCT c FROM t ORDER BY id", 6 },
                .{ "SELECT DISTINCT c FROM t ORDER BY id DESC", 6 },
                .{ "SELECT DISTINCT typeof(n) FROM t ORDER BY length(n), id", 5 },
                // The rows that are left out do not count for the limit.
                .{ "SELECT DISTINCT c FROM t ORDER BY c LIMIT 2", 2 },
                .{ "SELECT DISTINCT c FROM t ORDER BY c LIMIT 2 OFFSET 1", 2 },
                .{ "SELECT DISTINCT c FROM t ORDER BY id LIMIT 3 OFFSET 2", 3 },
                .{ "SELECT DISTINCT c FROM t ORDER BY id DESC LIMIT 1, 9", 5 },
                .{ "SELECT DISTINCT c FROM t ORDER BY c DESC, id LIMIT -1 OFFSET 5", 1 },
                .{ "SELECT DISTINCT c FROM t ORDER BY c LIMIT 0", 0 },
                .{ "SELECT DISTINCT b FROM k ORDER BY b", 2 },
                .{ "SELECT DISTINCT 1 AS n ORDER BY n LIMIT 1 OFFSET 1", 0 },
            };
            sources.clearRetainingCapacity();
            for (ordered) |case| {
                errdefer std.debug.print("sql: {s}\n", .{case[0]});
                try sources.append(arena, case[0]);
                const outcome = try answer(arena, opened.db, case[0]);
                try testing.expectEqual(null, outcome.refusal);
                try testing.expectEqual(case[1], outcome.rows.len);
            }
            // The tables have no index, so sqlite3 reads them in the same order, and these need no `ORDER BY`.
            try sources.appendSlice(arena, &.{ "SELECT DISTINCT n FROM t NOT INDEXED LIMIT 2 OFFSET 1", "SELECT DISTINCT c FROM t NOT INDEXED WHERE +id > 1 LIMIT 3" });
            _ = try compare(arena, space, sqlite3, "distinct.db", opened.db, sources.items, .same);

            const first = try answer(arena, opened.db, "SELECT DISTINCT n FROM t WHERE n = 1");
            try testing.expectEqualDeep(&[_][]const statements.Value{&.{.{ .integer = 1 }}}, first.rows);
        }
    }.run);
}

test "query: a statement with a DISTINCT is refused only for what sqlite3 computes" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions compute some parts at other times.
            if (is_old) return;
            try create(arena, space, sqlite3, "distinct.db", distinct_tables);
            var opened: Opened = undefined;
            try opened.init(space, "distinct.db");
            defer opened.deinit();
            const failing = "abs(-9223372036854775808)";
            const too_big = "0x10000000000000000";
            // These are compared as statements alone, with the rows before the one that is refused.
            for ([_]struct { []const u8, usize, ?Error }{
                .{ "SELECT DISTINCT abs(a) FROM third", 2, error.IntegerOverflow },
                .{ "SELECT DISTINCT abs(a) FROM third LIMIT 2", 2, null },
                .{ "SELECT DISTINCT abs(a) FROM third LIMIT 3", 2, error.IntegerOverflow },
                // The columns are computed for the rows that the offset skips, and for those that the limit leaves out.
                .{ "SELECT DISTINCT abs(a) FROM third LIMIT 1 OFFSET 3", 0, error.IntegerOverflow },
                .{ "SELECT DISTINCT id + abs(a) FROM third LIMIT 1 OFFSET 4", 0, error.IntegerOverflow },
                .{ "SELECT DISTINCT abs(a) FROM third ORDER BY b LIMIT 1", 0, error.IntegerOverflow },
                .{ "SELECT DISTINCT abs(a) FROM third ORDER BY 1", 0, error.IntegerOverflow },
                .{ "SELECT DISTINCT abs(a) FROM third ORDER BY id DESC", 1, error.IntegerOverflow },
                .{ "SELECT DISTINCT abs(a) FROM third WHERE id <> 4 ORDER BY id DESC", 3, null },
                // A term is computed only for a row that was not there before.
                .{ "SELECT DISTINCT 1 FROM third ORDER BY abs(a)", 1, null },
                .{ "SELECT DISTINCT a > 0 FROM third ORDER BY abs(a)", 0, error.IntegerOverflow },
                .{ "SELECT DISTINCT 1 FROM third WHERE abs(a)", 1, error.IntegerOverflow },
                .{ "SELECT DISTINCT " ++ failing ++ " FROM empty", 0, null },
                .{ "SELECT DISTINCT " ++ failing, 0, error.IntegerOverflow },
                .{ "SELECT DISTINCT a FROM third LIMIT 'x'", 0, error.DatatypeMismatch },
                // The collation of a column is looked for even if there are no rows.
                .{ "SELECT DISTINCT a COLLATE nope FROM empty", 0, error.UnknownCollation },
                .{ "SELECT DISTINCT id, a COLLATE nope FROM third LIMIT 0", 0, error.UnknownCollation },
                .{ "SELECT DISTINCT 'a' COLLATE nope", 0, error.UnknownCollation },
                .{ "SELECT DISTINCT 1 FROM empty ORDER BY a COLLATE nope", 0, error.UnknownCollation },
                .{ "SELECT DISTINCT " ++ too_big ++ " FROM empty", 0, error.HexTooBig },
                .{ "SELECT DISTINCT a > 0 FROM third ORDER BY id, " ++ too_big, 2, null },
                .{ "SELECT DISTINCT 1 ORDER BY " ++ too_big, 1, null },
                .{ "SELECT DISTINCT a FROM empty ORDER BY 2", 0, error.OutOfRange },
                .{ "SELECT DISTINCT nope FROM empty", 0, error.UnknownColumn },
            }) |case| {
                const sql, const row_count, const refusal = case;
                errdefer std.debug.print("sql: {s}\n", .{sql});
                var log: Io.Writer.Allocating = .init(arena);
                errdefer std.debug.print("{s}", .{log.written()});
                const outcome = try answer(arena, opened.db, sql);
                try testing.expectEqual(refusal, outcome.refusal);
                try testing.expectEqual(row_count, outcome.rows.len);
                const expected = try statements.run(arena, space, sqlite3, "distinct.db", &.{.{ .sql = sql, .columns = 1 + std.mem.count(u8, sql, "id, a COLLATE") }}, &log.writer);
                try testing.expectEqualDeep(expected[0].rows, outcome.rows);
                if (outcome.refusal) |err| try expectReason(err, expected[0].refusal) else try testing.expectEqual(null, expected[0].refusal);
            }
        }
    }.run);
}

test "query: operators do not see a COLLATE that comes from an alias" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            try create(arena, space, sqlite3, "alias.db",
                \\CREATE TABLE t(id INTEGER PRIMARY KEY, x);
                \\INSERT INTO t VALUES (1, 'a'), (2, 'B'), (3, 'A'), (4, 'b'), (5, 'a '), (6, 'A  ');
            );
            var opened: Opened = undefined;
            try opened.init(space, "alias.db");
            defer opened.deinit();
            const nocase: []const i64 = &.{ 1, 3, 5, 6, 2, 4 };
            const binary: []const i64 = &.{ 3, 6, 2, 1, 5, 4 };
            var sources: std.ArrayList([]const u8) = .empty;
            for ([_]struct { []const u8, []const i64 }{
                // The term is the alias, or has only these around it.
                .{ "z", nocase },
                .{ "2", nocase },
                .{ "+z", nocase },
                .{ "CAST(z AS TEXT)", nocase },
                .{ "+CAST(+z AS TEXT)", nocase },
                .{ "z COLLATE binary", binary },
                .{ "(x COLLATE nocase) || ''", nocase },
                .{ "substr(x COLLATE nocase, 1)", nocase },
                .{ "z || ''", binary },
                .{ "'' || z", binary },
                .{ "+z || ''", binary },
                .{ "substr(z, 1)", binary },
                .{ "substr(z, 1, 1)", &.{ 3, 6, 2, 1, 5, 4 } },
                .{ "coalesce(z, 1)", binary },
                .{ "CASE WHEN 1 THEN z END", binary },
                .{ "CASE z WHEN 5 THEN 1 ELSE x END", binary },
                // If another `COLLATE` is seen, the first one counts, even if it is that of the alias.
                .{ "z || ('' COLLATE binary)", nocase },
                .{ "('' COLLATE binary) || z", binary },
                .{ "+z || ('' COLLATE binary)", binary },
                .{ "substr(z, 1, 9 COLLATE binary)", nocase },
                .{ "CASE z WHEN 5 THEN 1 ELSE x || ('' COLLATE binary) END", nocase },
            }) |case| for ([_]struct { []const u8, usize, usize }{ .{ "", 0, 6 }, .{ " LIMIT 2", 0, 2 }, .{ " LIMIT 3 OFFSET 1", 1, 3 } }) |limit| {
                const sql = try std.fmt.allocPrint(arena, "SELECT id, x COLLATE nocase AS z FROM t ORDER BY {s}, id{s}", .{ case[0], limit[0] });
                errdefer std.debug.print("sql: {s}\n", .{sql});
                try sources.append(arena, sql);
                const outcome = try answer(arena, opened.db, sql);
                try testing.expectEqual(null, outcome.refusal);
                const expected = case[1][limit[1]..][0..limit[2]];
                try testing.expectEqual(expected.len, outcome.rows.len);
                for (expected, outcome.rows) |id, row| try testing.expectEqual(id, row[0].integer);
            };
            // Comparisons, in a condition and in a term.
            for ([_][]const u8{
                "z = 'A'",                "+z = 'A'",                      "z = 'A' COLLATE binary",        "+z = 'A' COLLATE binary",           "z || '' = 'A'",
                "'A' = z || ''",          "z || ('' COLLATE rtrim) = 'A'", "('' COLLATE rtrim) || z = 'A'", "z IN ('A', 'q')",                   "+z IN ('A', 'q')",
                "z || '' IN ('A', 'q')",  "z BETWEEN 'A' AND 'AB'",        "z || '' BETWEEN 'A' AND 'AB'",  "CASE z WHEN 'A' THEN 1 ELSE 0 END", "CASE z || '' WHEN 'A' THEN 1 ELSE 0 END",
                "nullif(z, 'A') IS NULL", "nullif(z || '', 'A') IS NULL",  "max(z, 'A') = 'a'",             "max(z || '', 'A') = 'A'",           "x = z AND 'a' = z",
            }) |condition| {
                try sources.append(arena, try std.fmt.allocPrint(arena, "SELECT id, x COLLATE nocase AS z FROM t WHERE {s} ORDER BY id", .{condition}));
                try sources.append(arena, try std.fmt.allocPrint(arena, "SELECT id, x COLLATE nocase AS z FROM t ORDER BY ({s}) DESC, id", .{condition}));
            }
            try testing.expect(try compare(arena, space, sqlite3, "alias.db", opened.db, sources.items, .same) > 300);

            // An alias also stands for a constant, a word, and conditions.
            if (is_old) return;
            const others = [_][]const u8{
                "SELECT id, true AS z FROM t WHERE 2 IS z",                           "SELECT id, true AS z FROM t WHERE 2 IS (z COLLATE nocase)",
                "SELECT id, true COLLATE nocase AS z FROM t WHERE 2 IS z",            "SELECT id, true COLLATE nocase AS z FROM t WHERE 1 IS z",
                "SELECT id, NULL AS z FROM t WHERE x IS z OR id = 1",                 "SELECT id, NULL AS z FROM t WHERE nullif(id, 2) IS z",
                "SELECT id, 9223372036854775808 AS z FROM t ORDER BY typeof(-z), id", "SELECT id, 9223372036854775808 AS z FROM t WHERE typeof(-z) = 'integer'",
                "SELECT id, x = 'a' AND id = 1 AS z FROM t WHERE z",                  "SELECT id, 'a' COLLATE nope AS z FROM t WHERE z || '' = 'a'",
                "SELECT id, 'a' COLLATE nope AS z FROM t ORDER BY z || '', id",       "SELECT id, 'a' COLLATE nope AS z FROM t ORDER BY z, id",
                "SELECT id, 'a' COLLATE nope AS z FROM t WHERE z = 'a'",              "SELECT id, 'a' COLLATE nope AS z FROM t WHERE +z = 'a'",
                "SELECT id, 'a' COLLATE nope AS z FROM t WHERE x IS z",               "SELECT id, NULL AS z FROM t WHERE (x COLLATE nope) IS z",
                "SELECT id, NULL AS z FROM t WHERE (x COLLATE nope) IS NULL",
            };
            _ = try compare(arena, space, sqlite3, "alias.db", opened.db, &others, .same);
        }
    }.run);
}

test "query: a statement with an ORDER BY is refused only for what sqlite3 computes" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions compute some parts at other times.
            if (is_old) return;
            try create(arena, space, sqlite3, "ordered.db", ordered_tables);
            var opened: Opened = undefined;
            try opened.init(space, "ordered.db");
            defer opened.deinit();
            const failing = "abs(-9223372036854775808)";
            const too_big = "0x10000000000000000";
            const cases = [_]struct { ?Error, []const u8 }{
                .{ error.OutOfRange, "SELECT id FROM t ORDER BY 2" },
                .{ error.OutOfRange, "SELECT id FROM t ORDER BY id, 0" },
                .{ error.OutOfRange, "SELECT 1 ORDER BY -1" },
                .{ error.UnknownColumn, "SELECT id FROM t ORDER BY nope" },
                .{ error.UnknownFunction, "SELECT id FROM t ORDER BY id, nope(1)" },
                .{ error.UnknownFunction, "SELECT 1 ORDER BY nope(1)" },
                .{ error.UnknownCollation, "SELECT a FROM empty ORDER BY a COLLATE nope" },
                .{ error.UnknownCollation, "SELECT id FROM t ORDER BY id, x COLLATE nope" },
                .{ error.UnknownCollation, "SELECT 1 ORDER BY 1 COLLATE nope" },
                .{ error.Syntax, "SELECT id FROM t ORDER BY id NULLS" },
                .{ error.DatatypeMismatch, "SELECT id FROM third ORDER BY b LIMIT 'x'" },
                // A term that changes nothing has no code.
                .{ error.HexTooBig, "SELECT a FROM empty ORDER BY " ++ too_big },
                .{ null, "SELECT id FROM third ORDER BY id, " ++ too_big },
                .{ null, "SELECT 1 ORDER BY " ++ too_big },
                .{ null, "SELECT 1 ORDER BY " ++ failing },
                .{ null, "SELECT a FROM empty ORDER BY " ++ failing },
                .{ error.IntegerOverflow, "SELECT id FROM third ORDER BY " ++ failing },
                .{ null, "SELECT id FROM third ORDER BY " ++ failing ++ " LIMIT 0" },
                .{ error.IntegerOverflow, "SELECT id FROM third ORDER BY abs(a) LIMIT 1" },
                .{ null, "SELECT id FROM third ORDER BY id DESC, abs(a)" },
                .{ error.IntegerOverflow, "SELECT id FROM third ORDER BY +id, abs(a)" },
                .{ error.IntegerOverflow, "SELECT id, abs(a) FROM third ORDER BY b" },
                .{ null, "SELECT id, abs(a) FROM third WHERE id <> 3 ORDER BY b" },
            };
            var sources: [cases.len][]const u8 = undefined;
            for (cases, &sources) |case, *source| {
                errdefer std.debug.print("sql: {s}\n", .{case[1]});
                source.* = case[1];
                try testing.expectEqual(case[0], (try answer(arena, opened.db, case[1])).refusal);
            }
            _ = try compare(arena, space, sqlite3, "ordered.db", opened.db, &sources, .same);

            // These are compared as statements alone. In an `INSERT`, sqlite3 computes the columns of every row before it looks at the limit.
            for ([_]struct { []const u8, usize, ?Error }{
                // By the rowid, the rows before the one that is refused are given, and by anything else, none are.
                .{ "ORDER BY id", 2, error.IntegerOverflow },
                .{ "ORDER BY rowid COLLATE nocase DESC NULLS FIRST, b", 2, error.IntegerOverflow },
                .{ "WHERE id < 5 ORDER BY id DESC", 1, error.IntegerOverflow },
                .{ "ORDER BY id DESC LIMIT 2", 2, null },
                .{ "ORDER BY -id", 0, error.IntegerOverflow },
                // With a limit, the columns are computed only for a row that is one of the first so far.
                .{ "ORDER BY b LIMIT 1", 0, error.IntegerOverflow },
                .{ "ORDER BY b DESC LIMIT 1", 1, null },
                .{ "ORDER BY b DESC LIMIT 1 OFFSET 1", 1, null },
                .{ "ORDER BY b DESC LIMIT 1 OFFSET 2", 0, error.IntegerOverflow },
                .{ "ORDER BY 1 + 0 LIMIT 2", 2, null },
                .{ "ORDER BY b DESC LIMIT 9223372036854775807 OFFSET 1", 0, error.IntegerOverflow },
            }) |case| {
                const sql = try std.fmt.allocPrint(arena, "SELECT id, abs(a) FROM third {s}", .{case[0]});
                errdefer std.debug.print("sql: {s}\n", .{sql});
                var log: Io.Writer.Allocating = .init(arena);
                errdefer std.debug.print("{s}", .{log.written()});
                const outcome = try answer(arena, opened.db, sql);
                try testing.expectEqual(case[2], outcome.refusal);
                try testing.expectEqual(case[1], outcome.rows.len);
                const expected = try statements.run(arena, space, sqlite3, "ordered.db", &.{.{ .sql = sql, .columns = 2 }}, &log.writer);
                try testing.expectEqualDeep(expected[0].rows, outcome.rows);
                if (outcome.refusal) |err| try expectReason(err, expected[0].refusal) else try testing.expectEqual(null, expected[0].refusal);
            }
        }
    }.run);
}

/// Counts the bytes that are allocated at the same time, and can have too little memory.
const PeakAllocator = struct {
    child: Allocator,
    live: usize = 0,
    peak: usize = 0,
    /// The most bytes that there can be at the same time.
    limit: usize = std.math.maxInt(usize),
    /// How many allocations there were, with those that failed.
    count: usize = 0,
    /// The only allocation that fails whatever the limit is, counting from 0.
    failing: ?usize = null,

    fn allocator(self: *PeakAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn change(self: *PeakAllocator, old: usize, new: usize) void {
        self.live = self.live - old + new;
        self.peak = @max(self.peak, self.live);
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, address: usize) ?[*]u8 {
        const self: *PeakAllocator = @ptrCast(@alignCast(context));
        defer self.count += 1;
        if (self.count == self.failing or len > self.limit - self.live) return null;
        const memory = self.child.rawAlloc(len, alignment, address) orelse return null;
        self.change(0, len);
        return memory;
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, address: usize) bool {
        const self: *PeakAllocator = @ptrCast(@alignCast(context));
        if (len -| memory.len > self.limit - self.live) return false;
        if (!self.child.rawResize(memory, alignment, len, address)) return false;
        self.change(memory.len, len);
        return true;
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, address: usize) ?[*]u8 {
        const self: *PeakAllocator = @ptrCast(@alignCast(context));
        if (len -| memory.len > self.limit - self.live) return null;
        const moved = self.child.rawRemap(memory, alignment, len, address) orelse return null;
        self.change(memory.len, len);
        return moved;
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, address: usize) void {
        const self: *PeakAllocator = @ptrCast(@alignCast(context));
        self.child.rawFree(memory, alignment, address);
        self.change(memory.len, 0);
    }
};

test "query: sorting with a LIMIT needs memory for the rows that it gives, not for those of the table" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            const body_len = 500;
            for ([_]usize{ 1_000, 10_000 }) |row_count| {
                const database = try std.fmt.allocPrint(arena, "rows-{d}.db", .{row_count});
                try create(arena, space, sqlite3, database, try std.fmt.allocPrint(arena,
                    \\CREATE TABLE t(id INTEGER PRIMARY KEY, a, body);
                    \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < {d})
                    \\INSERT INTO t SELECT i, i * 7919 % 10007, printf('%.*c', {d}, 'x') FROM n;
                , .{ row_count, body_len }));
                var opened: Opened = undefined;
                try opened.init(space, database);
                defer opened.deinit();
                // What is needed besides the sorted rows: at most 8 pages, and a few smaller things.
                const other_size = 128 * 1024;
                for ([_]struct { []const u8, usize }{
                    .{ "SELECT id, body FROM t ORDER BY a, id", row_count },
                    .{ "SELECT id, body FROM t ORDER BY a, id LIMIT 10", 10 },
                    .{ "SELECT id, body FROM t ORDER BY a, id LIMIT 10 OFFSET 90", 100 },
                    // Every row comes before all earlier ones.
                    .{ "SELECT id, body FROM t ORDER BY -id LIMIT 10", 10 },
                    .{ "SELECT id, body FROM t ORDER BY id DESC", 0 },
                }) |case| {
                    const sql, const held = case;
                    var counted: PeakAllocator = .{ .child = testing.allocator };
                    const db: *azito.Database = try .open(counted.allocator(), opened.file, .{ .cache_pages = 8 });
                    defer db.close();
                    var rows = try db.query(sql);
                    defer rows.deinit();
                    while (try rows.next()) |_| {}
                    errdefer std.debug.print("{d} rows: {d} bytes for {s}\n", .{ row_count, counted.peak, sql });
                    try testing.expect(counted.peak >= held * body_len);
                    try testing.expect(counted.peak <= 2 * held * body_len + other_size);
                    _ = try compare(arena, space, sqlite3, database, opened.db, &.{sql}, .same);
                }
            }
        }
    }.run);
}

test "query: a join that could be read in another order is not refused for a lack of memory if the written one has enough" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            for ([_]usize{ 60, 4_000 }) |row_count| {
                const database = try std.fmt.allocPrint(arena, "held-{d}.db", .{row_count});
                try create(arena, space, sqlite3, database, try std.fmt.allocPrint(arena,
                    \\CREATE TABLE g(id INTEGER PRIMARY KEY, k INT, body TEXT);
                    \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < {d}) INSERT INTO g SELECT i, i * 7 % 20, printf('%0500d', i) FROM n;
                    \\CREATE INDEX gk ON g(k);
                    \\CREATE TABLE h(id INTEGER PRIMARY KEY, k INT);
                    \\INSERT INTO h SELECT id, id - 1 FROM g WHERE id <= 20;
                , .{row_count}));
                var opened: Opened = undefined;
                try opened.init(space, database);
                defer opened.deinit();
                for ([_]struct { []const u8, bool }{
                    // Whether the written order can do without holding most of the rows.
                    .{ "SELECT g.id, g.body FROM g {J} h ON h.k = g.k", true },
                    .{ "SELECT g.id, g.body FROM g {J} h ON h.k = g.k LIMIT 3900", true },
                    .{ "SELECT g.id, g.body FROM g {J} h ON h.k = g.k ORDER BY g.id", true },
                    .{ "SELECT g.id, g.body FROM g {J} h ON h.k = g.k ORDER BY g.body", false },
                    .{ "SELECT DISTINCT g.body FROM g {J} h ON h.k = g.k", false },
                    .{ "SELECT g.body, count(*) FROM g {J} h ON h.k = g.k GROUP BY g.body", false },
                    .{ "SELECT max(g.body), count(*) FROM g {J} h ON h.k = g.k", true },
                }) |case| {
                    const form, const needs_little = case;
                    errdefer std.debug.print("{d} rows: {s}\n", .{ row_count, form });
                    const sql = try std.mem.replaceOwned(u8, arena, form, "{J}", "JOIN");
                    const in_written_order = try std.mem.replaceOwned(u8, arena, form, "{J}", "CROSS JOIN");
                    var limited: PeakAllocator = .{ .child = testing.allocator };
                    const db: *azito.Database = try .open(limited.allocator(), opened.file, .{ .cache_pages = 8 });
                    defer db.close();
                    const expected = try answer(arena, db, in_written_order);
                    try testing.expectEqual(null, expected.refusal);
                    const statement = try db.prepare(sql);
                    defer statement.deinit();
                    try testing.expect(statement.plan.reordered != null);

                    if (row_count > 60) {
                        // The rows take 2 MB.
                        limited.limit = 512 * 1024;
                        const written = try answer(arena, db, in_written_order);
                        const outcome = try answer(arena, db, sql);
                        try testing.expectEqual(@as(?Error, if (needs_little) null else error.OutOfMemory), written.refusal);
                        try testing.expectEqual(written.refusal, outcome.refusal);
                        // They come in the written order, because there is no room to hold them in the other one. If both are refused, how many came before that is not always the same.
                        const shared = if (needs_little) written.rows.len else @min(written.rows.len, outcome.rows.len);
                        try testing.expectEqualDeep(written.rows[0..shared], outcome.rows[0..if (needs_little) outcome.rows.len else shared]);
                        // With enough memory again, the prepared statement uses the other order again.
                        _ = try collect(arena, try statement.query());
                        limited.limit = std.math.maxInt(usize);
                        const again = try collect(arena, try statement.query());
                        try testing.expect(statement.plan.reordered != null);
                        try testing.expectEqual(null, again.refusal);
                        try testing.expectEqual(expected.rows.len, again.rows.len);
                        continue;
                    }

                    // Once the statement has started, no single allocation is the reason to refuse it, in whatever part of it that is.
                    const rows_text = try sorted(arena, expected.rows);
                    const before = limited.count;
                    _ = try collect(arena, try statement.query());
                    const count = limited.count - before;
                    try testing.expect(count > 10);
                    for (0..count) |index| {
                        errdefer std.debug.print("allocation {d} of {d}\n", .{ index, count });
                        const rows = try statement.query();
                        try testing.expect(statement.plan.reordered != null);
                        limited.failing = limited.count + index;
                        defer limited.failing = null;
                        const outcome = try collect(arena, rows);
                        try testing.expectEqual(null, outcome.refusal);
                        try testing.expectEqualDeep(rows_text, try sorted(arena, outcome.rows));
                    }
                    // Nor is one that only the other order needs before that. The statement can be prepared without it, and uses that order the next time.
                    const before_prepare = limited.count;
                    (try db.prepare(sql)).deinit();
                    var without_order: usize = 0;
                    for (0..limited.count - before_prepare) |index| {
                        limited.failing = limited.count + index;
                        const prepared = db.prepare(sql);
                        limited.failing = null;
                        const one = prepared catch |err| {
                            try testing.expectEqual(error.OutOfMemory, err);
                            continue;
                        };
                        defer one.deinit();
                        try testing.expectEqual(one.plan.reordered == null, one.plan.lacks_memory);
                        without_order += @intFromBool(one.plan.lacks_memory);
                        const outcome = try collect(arena, try one.query());
                        try testing.expect(one.plan.reordered != null);
                        try testing.expectEqual(null, outcome.refusal);
                        try testing.expectEqualDeep(rows_text, try sorted(arena, outcome.rows));
                    }
                    try testing.expect(without_order > 0);
                }
            }
        }
    }.run);
}

test "query: an ORDER BY reads no more of a big table than it needs" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            // More than 1000 pages. The blob of the second row takes more than 1000 others.
            try create(arena, space, sqlite3, "wide-order.db",
                \\PRAGMA page_size = 1024;
                \\CREATE TABLE t(id INTEGER PRIMARY KEY, a, body);
                \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 3000) INSERT INTO t SELECT i, i, zeroblob(400) FROM n;
                \\CREATE TABLE few(id INTEGER PRIMARY KEY, a, body);
                \\INSERT INTO few VALUES (1, 'a', x'01'), (2, 'b', zeroblob(1100000)), (3, 'c', x'03');
            );
            for ([_]struct { []const u8, bool }{
                .{ "SELECT id FROM t ORDER BY a", true },
                .{ "SELECT id FROM t ORDER BY a LIMIT 1", true },
                // The table is read from one of its ends.
                .{ "SELECT id, a FROM t ORDER BY id, a LIMIT 3", false },
                .{ "SELECT id, a FROM t ORDER BY id DESC LIMIT 3", false },
                .{ "SELECT id, a FROM t WHERE a < 2999 ORDER BY rowid DESC LIMIT 1 OFFSET 2", false },
                .{ "SELECT id FROM t ORDER BY a LIMIT 0", false },
                // The blob is read only for a row that can be one of the first.
                .{ "SELECT body FROM few ORDER BY a LIMIT 1", false },
                .{ "SELECT body FROM few ORDER BY a LIMIT 2", true },
                .{ "SELECT id FROM few ORDER BY a DESC", false },
                .{ "SELECT id FROM few ORDER BY id, body", false },
            }) |case| {
                errdefer std.debug.print("sql: {s}\n", .{case[0]});
                var opened: Opened = undefined;
                try opened.init(space, "wide-order.db");
                defer opened.deinit();
                var counted: azito.FaultStorage = .init(testing.allocator, .{ .n = std.math.maxInt(u64), .options = .{ .op = .read } });
                const file = try counted.wrap(try opened.files.openReadOnly());
                defer file.close();
                const db: *azito.Database = try .open(testing.allocator, file, .{});
                defer db.close();
                const before = counted.count;
                _ = try answer(arena, db, case[0]);
                const reads = counted.count - before;
                errdefer std.debug.print("reads: {d}\n", .{reads});
                try testing.expect(if (case[1]) reads > 1000 else reads < 20);
                _ = try compare(arena, space, sqlite3, "wide-order.db", opened.db, &.{case[0]}, .same);
            }
        }
    }.run);
}

test "query: every table of the fixtures gives the rows of sqlite3 to filters and expressions" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            var row_count: usize = 0;
            var refused_count: usize = 0;
            for (try fixtures_tests.listFixtures(arena)) |fixture| {
                errdefer std.debug.print("{s}.db\n", .{fixture.name});
                const bytes = try fixture.read(arena, "db");
                try space.dir.writeFile(space.io, .{ .sub_path = "copy.db", .data = bytes });
                var opened: Opened = undefined;
                try opened.init(space, "copy.db");
                defer opened.deinit();
                var sources: std.ArrayList([]const u8) = .empty;
                for (try opened.db.entries()) |entry| if (entry.object == .table) {
                    try writeSources(arena, &sources, entry.name, entry.object.table.definition.columns);
                };
                if (bytes[59] != 1) {
                    // The text is in UTF-16.
                    try sources.append(arena, "SELECT 1");
                    for (sources.items) |sql| try testing.expectError(error.Unsupported, opened.db.query(sql));
                    refused_count += 1;
                    continue;
                }
                row_count += try compare(arena, space, sqlite3, "copy.db", opened.db, sources.items, .any);
            }
            try testing.expect(row_count > 5000);
            try testing.expectEqual(2, refused_count);
        }
    }.run);
}

/// Adds statements that use every column of `table` in a condition and in an expression.
fn writeSources(arena: Allocator, sources: *std.ArrayList([]const u8), table: []const u8, columns: []const azito.create_table.Column) !void {
    try sources.append(arena, try std.fmt.allocPrint(arena, "SELECT * FROM \"{s}\"", .{table}));
    const last = columns[columns.len - 1].name;
    for (columns) |column| for ([_][]const u8{
        "SELECT typeof(\"{0s}\"), length(\"{0s}\"), \"{1s}\" FROM \"{2s}\" WHERE \"{0s}\" IS NOT NULL",
        "SELECT \"{0s}\" || '/' || \"{1s}\" AS z, * FROM \"{2s}\" WHERE length(z) % 3 = 1 AND \"{1s}\" > 5",
        "SELECT 1, \"{1s}\" FROM \"{2s}\" WHERE \"{0s}\" LIKE '%a%' OR \"{0s}\" BETWEEN -5 AND 20000",
        "SELECT CASE WHEN \"{0s}\" < 10 THEN -\"{0s}\" ELSE substr(\"{0s}\", 2, 9) END FROM \"{2s}\" WHERE \"{0s}\" IN (1, 'bob', 25, 9, 'after', 1.5) OR \"{1s}\" IS NULL",
    }) |form| {
        var sql: []const u8 = form;
        for ([_][]const u8{ "{0s}", "{1s}", "{2s}" }, [_][]const u8{ column.name, last, table }) |mark, name| {
            sql = try std.mem.replaceOwned(u8, arena, sql, mark, name);
        }
        try sources.append(arena, sql);
    };
}

test "query: the overflow pages of a long blob are read only if the blob is needed" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            // Each blob takes more than 1000 pages.
            try create(arena, space, sqlite3, "long.db",
                \\PRAGMA page_size = 1024;
                \\CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT, body BLOB);
                \\INSERT INTO t VALUES (1, 'a', zeroblob(1100000)), (2, 'b', x'01'), (3, 'c', zeroblob(1200000));
                \\CREATE TABLE k(body BLOB, name TEXT PRIMARY KEY) WITHOUT ROWID;
                \\INSERT INTO k SELECT body, name FROM t;
            );
            for ([_]struct { []const u8, bool }{
                .{ "SELECT * FROM t", true },
                .{ "SELECT length(body) FROM t WHERE id = 1", true },
                .{ "SELECT id, name || '!' FROM t WHERE name <> 'b'", false },
                .{ "SELECT 1 FROM t", false },
                .{ "SELECT body FROM t WHERE name = 'b'", false },
                .{ "SELECT name FROM k WHERE name > 'a'", false },
                .{ "SELECT body FROM k WHERE name > 'b'", true },
                // A row that is found by its values is read again only as far as it is needed.
                .{ "SELECT x.name, y.body FROM t x JOIN t y ON y.name = x.name AND x.id = 2", false },
                .{ "SELECT x.name, y.name, y.body IS NULL FROM t x LEFT JOIN t y ON y.name = x.name || 'x'", false },
                .{ "SELECT x.id, y.name, y.body FROM t x JOIN t y ON +y.id = x.id AND y.name = substr('abc', x.id, 1) AND y.id <> 3", true },
                .{ "SELECT x.id, y.name, y.body FROM t x LEFT JOIN k y ON y.name COLLATE nocase = substr('cAB', x.id, 1)", true },
            }) |case| {
                errdefer std.debug.print("sql: {s}\n", .{case[0]});
                var opened: Opened = undefined;
                try opened.init(space, "long.db");
                defer opened.deinit();
                var counted: azito.FaultStorage = .init(testing.allocator, .{ .n = std.math.maxInt(u64), .options = .{ .op = .read } });
                const file = try counted.wrap(try opened.files.openReadOnly());
                defer file.close();
                const db: *azito.Database = try .open(testing.allocator, file, .{});
                defer db.close();
                const before = counted.count;
                _ = try answer(arena, db, case[0]);
                const reads = counted.count - before;
                errdefer std.debug.print("reads: {d}\n", .{reads});
                try testing.expect(if (case[1]) reads > 1000 else reads < 10);
                _ = try compare(arena, space, sqlite3, "long.db", opened.db, &.{case[0]}, .same);
            }
        }
    }.run);
}

test "query: a row whose header does not fit in its page is read" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            var sql: Io.Writer.Allocating = .init(arena);
            const count = 1200;
            try sql.writer.writeAll("PRAGMA page_size = 512;\nCREATE TABLE t(c0");
            for (1..count) |i| try sql.writer.print(", c{d}", .{i});
            try sql.writer.writeAll(");\nINSERT INTO t VALUES ('x'");
            for (1..count) |i| if (i % 100 == 0) try sql.writer.print(", zeroblob({d})", .{i * 2}) else try sql.writer.print(", {d}", .{i});
            try sql.writer.writeAll(");\n");
            try create(arena, space, sqlite3, "wide.db", sql.written());
            var opened: Opened = undefined;
            try opened.init(space, "wide.db");
            defer opened.deinit();
            _ = try compare(arena, space, sqlite3, "wide.db", opened.db, &.{
                "SELECT c0 FROM t",
                "SELECT c1199, c700, c3, length(c900), c899, c901 FROM t WHERE c600 = zeroblob AND c1 = 1",
                "SELECT c1199, c700, c3, length(c900), c899, c901, c1 FROM t WHERE c300 > c299 AND c1 = 1",
            }, .same);
        }
    }.run);
}

test "query: a database that stays open sees what sqlite3 changed before each statement" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "live.db", "CREATE TABLE t(a);\nINSERT INTO t VALUES (1);\n");
            var opened: Opened = undefined;
            try opened.init(space, "live.db");
            defer opened.deinit();
            for ([_]struct { []const u8, usize }{
                .{ "INSERT INTO t VALUES (2), (3)", 3 },
                .{ "ALTER TABLE t RENAME TO old; CREATE TABLE t(b, a); INSERT INTO t VALUES (4, 5)", 1 },
                .{ "PRAGMA page_size = 512; VACUUM", 1 },
                .{ "DELETE FROM t", 0 },
            }) |case| {
                errdefer std.debug.print("{s}\n", .{case[0]});
                const result = try sqlite3.run(space, "live.db", &.{case[0]}, .{});
                defer result.deinit(space.gpa);
                try testing.expect(result.term.success());
                try testing.expectEqual(case[1], try compare(arena, space, sqlite3, "live.db", opened.db, &.{"SELECT *, a + 1 FROM t"}, .same));
            }
        }
    }.run);
}

test "query: a prepared join reads the tables in the order that fits the indexes of each time" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            const database = "live-join.db";
            try create(arena, space, sqlite3, database, "CREATE TABLE a(id INTEGER PRIMARY KEY, k);\nCREATE TABLE b(k, n);\nINSERT INTO a VALUES (1, 1), (2, 2), (3, 2);\nINSERT INTO b VALUES (2, 'x'), (2, 'y'), (1, 'z');\n");
            var opened: Opened = undefined;
            try opened.init(space, database);
            defer opened.deinit();
            const sql = "SELECT *, ?1 FROM b JOIN a USING (k) WHERE a.id + 0 > ?1 ORDER BY b.n, a.id";
            const statement = try opened.db.prepare(sql);
            defer statement.deinit();
            for ([_]struct { []const u8, bool }{
                .{ "SELECT 1", false },
                .{ "CREATE INDEX bk ON b(k)", true },
                .{ "DROP INDEX bk", false },
                .{ "CREATE INDEX bk ON b(k); CREATE INDEX ak ON a(k)", false },
                .{ "DROP INDEX ak; INSERT INTO b VALUES (2, 'w')", true },
            }) |case| {
                errdefer std.debug.print("{s}\n", .{case[0]});
                const result = try sqlite3.run(space, database, &.{case[0]}, .{});
                defer result.deinit(space.gpa);
                try testing.expect(result.term.success());
                for ([_]i64{ 0, 2, 9 }) |least| {
                    try statement.bind(1, .{ .integer = least });
                    const outcome = try collect(arena, try statement.query());
                    try testing.expectEqual(case[1], statement.plan.reordered != null);
                    const text = try std.fmt.allocPrint(arena, "{d}", .{least});
                    const written = try std.mem.replaceOwned(u8, arena, sql, " JOIN ", " CROSS JOIN ");
                    const expected = try answer(arena, opened.db, try std.mem.replaceOwned(u8, arena, written, "?1", text));
                    try testing.expectEqual(null, outcome.refusal);
                    try testing.expectEqualDeep(expected, outcome);
                }
                _ = try compare(arena, space, sqlite3, database, opened.db, &.{try std.mem.replaceOwned(u8, arena, sql, "?1", "1")}, .same);
            }
        }
    }.run);
}

test "query: random statements have the answers of sqlite3" {
    try compareRandomSeeds(.none);
}

test "query: random statements with a condition on the rowid have the answers of sqlite3" {
    try compareRandomSeeds(.one);
}

/// How many conditions of a random statement limit the rowid.
const RowidConditions = enum { none, one };

fn compareRandomSeeds(comptime rowid_conditions: RowidConditions) !void {
    try forEach(struct {
        fn run(_: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions are lazy in other places, and read some numbers in another way.
            if (is_old) return;
            var seen: Seen = .{};
            for (0..seeds.count) |seed| {
                errdefer std.debug.print("seed: {d}\n", .{seed});
                var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
                defer arena_state.deinit();
                var prng: std.Random.DefaultPrng = .init(seed);
                try compareRandom(arena_state.allocator(), space, sqlite3, prng.random(), rowid_conditions, &seen);
            }
            // The comparison means little if some kinds of results never come up.
            errdefer std.debug.print("{any}\n", .{seen});
            for ([_]usize{ seen.rows, seen.dropped, seen.refused_at_start, seen.refused_later }) |count| try testing.expect(count > 5 * seeds.count);
            // About 1 in 30,000 statements. With `rowid = 1`, sqlite3 can put the 1 in the place of the rowid in another condition. Then it computes
            // that one before the first row. This makes it about 1 in 1,000.
            try testing.expect(seen.excluded <= if (rowid_conditions == .none) seeds.count / 25 else seeds.count / 3);
        }
    }.run);
}

/// How many times each kind of result came up.
const Seen = struct {
    rows: usize = 0,
    /// Rows that the `WHERE` left out.
    dropped: usize = 0,
    refused_at_start: usize = 0,
    refused_later: usize = 0,
    /// Statements that only one of the two refused, or for another reason, because sqlite3 changed a condition.
    excluded: usize = 0,
};

fn compareRandom(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, random: std.Random, rowid_conditions: RowidConditions, seen: *Seen) !void {
    var generator: Generator = .{ .arena = arena, .random = random };
    var table = try generator.table();
    const rows = try arena.alloc([]const azito.record.Value, random.uintAtMost(usize, 4));
    for (rows) |*row| {
        const values = try arena.alloc(azito.record.Value, table.columns.len);
        for (values) |*value| value.* = generator.cell();
        row.* = values;
    }
    table.rows = rows;
    var setup: Io.Writer.Allocating = .init(arena);
    try setup.writer.print("DROP TABLE IF EXISTS t;\n{s};\n", .{try table.definitionSql(arena)});
    for (rows, 1..) |row, k| {
        try setup.writer.print("INSERT INTO t VALUES ({d}", .{k});
        for (row) |value| {
            try setup.writer.writeAll(", ");
            try writeValue(&setup.writer, value);
        }
        try setup.writer.writeAll(");\n");
    }
    try create(arena, space, sqlite3, "random.db", setup.written());
    var opened: Opened = undefined;
    try opened.init(space, "random.db");
    defer opened.deinit();

    const per_seed = 200;
    var log: Io.Writer.Allocating = .init(arena);
    errdefer std.debug.print("{s}", .{log.written()});
    var list: std.ArrayList(statements.Statement) = .empty;
    try list.append(arena, .{ .sql = "CREATE TEMP TABLE answer(n, a, b)", .columns = 0 });
    var outcomes: [per_seed]Outcome = undefined;
    var sources: [per_seed][]const u8 = undefined;
    var troubles: [per_seed]@FieldType(Generator, "trouble") = undefined;
    for (&sources, &outcomes, 0..) |*source, *outcome, n| {
        generator.chooseTrouble();
        troubles[n] = generator.trouble;
        const columns = try std.fmt.allocPrint(arena, "({s}), ({s})", .{ try generator.source(), try generator.source() });
        var rest: Io.Writer.Allocating = .init(arena);
        try rest.writer.writeAll("FROM t");
        const condition_count = random.uintAtMost(usize, 3) + @intFromBool(rowid_conditions == .one);
        // sqlite3 uses only one condition for each end of a range of rowids, so there is no second one here.
        const rowid_place = if (rowid_conditions == .one) random.uintLessThan(usize, condition_count) else null;
        for (0..condition_count) |i| {
            if (i == rowid_place) {
                try rest.writer.print(" {s} {s}", .{ if (i == 0) "WHERE" else "AND", try rowidCondition(arena, random, generator.trouble == .computed) });
                continue;
            }
            // With a `+`, sqlite3 does not use the rowid to skip rows. It would not compute the other conditions for those.
            var condition: []const u8 = try std.fmt.allocPrint(arena, "({s})", .{try generator.source()});
            for ([_][2][]const u8{ .{ "(k)", "(+k)" }, .{ "(rowid)", "(+rowid)" } }) |change| condition = try std.mem.replaceOwned(u8, arena, condition, change[0], change[1]);
            // If sqlite3 thinks of using a comparison to look for the rows, it can look up another collation than the one that it compares with.
            const sign = if (generator.trouble == .collation) "+" else "";
            try rest.writer.print(" {s} {s}{s}", .{ if (i == 0) "WHERE" else "AND", sign, condition });
        }
        source.* = try std.fmt.allocPrint(arena, "SELECT {s} {s}", .{ columns, rest.written() });
        outcome.* = try answer(arena, opened.db, source.*);
        try list.append(arena, .{ .sql = try std.fmt.allocPrint(arena, "INSERT INTO answer SELECT {d}, {s} {s}", .{ n, columns, rest.written() }), .columns = 0 });
    }
    try list.append(arena, .{ .sql = "SELECT n, a, b FROM answer ORDER BY rowid", .columns = 3 });
    const answers = try statements.run(arena, space, sqlite3, "random.db", list.items, &log.writer);
    var stored = answers[answers.len - 1].rows;
    for (sources, outcomes, answers[1..][0..per_seed], 0..) |source, outcome, expected, n| {
        var end: usize = 0;
        while (end < stored.len and stored[end][0].integer == n) end += 1;
        const found = stored[0..end];
        stored = stored[end..];
        errdefer std.debug.print("{s}\nsql: {s}\nsqlite3: {any} {?s}\nazito: {any}\n", .{ setup.written(), source, found, expected.refusal, outcome });
        const is_same_refusal = if (outcome.refusal) |err| if (expectReason(err, expected.refusal)) |_| true else |_| false else expected.refusal == null;
        if (!is_same_refusal) {
            // sqlite3 can change a condition after what it learned from another one, or from a column that is never NULL. Then it
            // computes less, or in another order. This can only matter to what is refused while a row is computed.
            const is_from_row = troubles[n] == .computed and outcome.column_count != null;
            if (!is_from_row) return error.AnotherRefusal;
            seen.excluded += 1;
            continue;
        }
        if (outcome.refusal != null) {
            (if (outcome.column_count == null) &seen.refused_at_start else &seen.refused_later).* += 1;
            continue;
        }
        try testing.expectEqual(found.len, outcome.rows.len);
        for (found, outcome.rows) |want, row| try testing.expectEqualDeep(want[1..], row);
        seen.rows += found.len;
        seen.dropped += rows.len - found.len;
    }
}

/// Makes a condition that limits the rowid. If `can_fail`, a value in it can be refused when it is computed.
fn rowidCondition(arena: Allocator, random: std.Random, can_fail: bool) ![]const u8 {
    const values = [_][]const u8{ "1", "2", "3", "4", "'2'", "' 3.0 '", "1.0", "2.5", "'1x'", "'a'", "''", "x'31'", "NULL", "1 + 1", "-1", "9223372036854775808", "-9e999", "true" };
    var texts: [3][]const u8 = undefined;
    for (&texts) |*text| text.* = if (can_fail and random.uintLessThan(u8, 6) == 0) limit_failing else values[random.uintLessThan(usize, values.len)];
    const comparisons = [_][]const u8{ "=", "=", "IS", "<", "<=", ">", ">=" };
    const comparison = comparisons[random.uintLessThan(usize, comparisons.len)];
    const names = [_][]const u8{ "k", "rowid", "t._rowid_", "(k)", "k COLLATE nocase" };
    const name = names[random.uintLessThan(usize, names.len)];
    return switch (random.uintLessThan(u8, 6)) {
        0, 1 => std.fmt.allocPrint(arena, "{s} {s} {s}", .{ name, comparison, texts[0] }),
        2 => std.fmt.allocPrint(arena, "{s} {s} {s}", .{ texts[0], comparison, name }),
        3 => std.fmt.allocPrint(arena, "{s} BETWEEN {s} AND {s}", .{ name, texts[0], texts[1] }),
        4 => std.fmt.allocPrint(arena, "{s} IN ({s}, {s}, {s})", .{ name, texts[0], texts[1], texts[2] }),
        else => std.fmt.allocPrint(arena, "(rowid = {s} OR {s} = k)", .{ texts[0], texts[1] }),
    };
}

test "query: the statements of every seed have the answers of sqlite3" {
    try forEach(struct {
        fn run(_: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions are lazy in other places, and read some numbers in another way.
            if (is_old) return;
            var seen: SeenAnswers = .{};
            for (0..seeds.count) |seed| {
                var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                var log: Io.Writer.Allocating = .init(arena);
                errdefer std.debug.print("{s}", .{log.written()});
                try compareScript(arena, space, sqlite3, seed, try query_gen.generate(arena, seed), &seen, &log.writer);
            }
            errdefer std.debug.print("{any}\n", .{seen});
            try testing.expectEqual(query_gen.query_count * seeds.count, seen.with_rows + seen.without_rows + seen.refused_at_start + seen.refused_later);
            // The comparison means little if some kinds of results never come up.
            try testing.expect(seen.with_rows > 10 * seeds.count);
            try testing.expect(seen.without_rows > 3 * seeds.count);
            try testing.expect(seen.refused_at_start > seeds.count);
            try testing.expect(seen.refused_later > seeds.count / 2);
            try testing.expect(seen.limited_with_rows > 2 * seeds.count);
            try testing.expect(seen.refused_limit > seeds.count / 4);
            try testing.expect(seen.ordered_with_rows > 5 * seeds.count);
            try testing.expect(seen.ordered_and_limited > seeds.count);
            try testing.expect(seen.distinct_with_rows > 2 * seeds.count);
            try testing.expect(seen.distinct_shorter > seeds.count);
            try testing.expect(seen.rowid_with_rows > seeds.count);
            try testing.expect(seen.rowid_shorter > seeds.count);
            try testing.expect(seen.aggregated > 3 * seeds.count);
            try testing.expect(seen.aggregate_refused > seeds.count / 4);
            try testing.expect(seen.misused > seeds.count / 2);
            try testing.expect(seen.grouped > 3 * seeds.count);
            try testing.expect(seen.grouped_with_rows > seeds.count);
            try testing.expect(seen.having_with_rows > seeds.count);
            try testing.expect(seen.having_shorter > seeds.count);
            try testing.expect(seen.joined > seeds.count);
            try testing.expect(seen.joined_distinct > seeds.count / 10);
            try testing.expect(seen.with_open_row <= seeds.count / 50);
        }
    }.run);
}

test "query: the joins of every seed have the answers of sqlite3" {
    try forEach(struct {
        fn run(_: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions are lazy in other places, and read some numbers in another way.
            if (is_old) return;
            var seen: SeenAnswers = .{};
            for (0..seeds.count) |seed| {
                var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                var log: Io.Writer.Allocating = .init(arena);
                errdefer std.debug.print("{s}", .{log.written()});
                try compareScript(arena, space, sqlite3, seed, try query_gen.generateJoins(arena, seed), &seen, &log.writer);
            }
            errdefer std.debug.print("{any}\n", .{seen});
            try testing.expectEqual(query_gen.join_count * seeds.count, seen.with_rows + seen.without_rows + seen.refused_at_start + seen.refused_later);
            // The comparison means little if some kinds of results never come up.
            try testing.expect(seen.with_rows > 15 * seeds.count);
            try testing.expect(seen.without_rows > 5 * seeds.count);
            try testing.expect(seen.refused_at_start > 2 * seeds.count);
            try testing.expect(seen.refused_later > seeds.count / 2);
            try testing.expect(seen.of_three_tables > 5 * seeds.count);
            try testing.expect(seen.left_longer > 2 * seeds.count);
            try testing.expect(seen.right_longer > 2 * seeds.count);
            try testing.expect(seen.shared_with_rows > 2 * seeds.count);
            try testing.expect(seen.limited_with_rows > seeds.count);
            try testing.expect(seen.ordered_with_rows > 5 * seeds.count);
            try testing.expect(seen.distinct_with_rows > seeds.count);
            try testing.expect(seen.distinct_shorter > seeds.count);
            try testing.expect(seen.aggregated > seeds.count);
            try testing.expect(seen.grouped_with_rows > seeds.count);
            try testing.expect(seen.with_open_row <= seeds.count / 50);
        }
    }.run);
}

test "query: the statements for indexes of every seed have the answers of sqlite3" {
    try forEach(struct {
        fn run(_: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions are lazy in other places, and read some numbers in another way.
            if (is_old) return;
            var seen: SeenAnswers = .{};
            for (0..seeds.count) |seed| {
                var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                var log: Io.Writer.Allocating = .init(arena);
                errdefer std.debug.print("{s}", .{log.written()});
                try compareScript(arena, space, sqlite3, seed, try query_gen.generateIndexed(arena, seed), &seen, &log.writer);
            }
            errdefer std.debug.print("{any}\n", .{seen});
            try testing.expectEqual(query_gen.indexed_count * seeds.count, seen.with_rows + seen.without_rows);
            // The comparison means little if an index is hardly ever used, or never finds anything.
            try testing.expect(seen.with_index > query_gen.indexed_count * seeds.count / 2);
            try testing.expect(seen.with_index_and_rows > query_gen.indexed_count * seeds.count / 4);
            try testing.expect(seen.ordered_with_rows > 5 * seeds.count);
            try testing.expect(seen.ordered_and_limited > 2 * seeds.count);
            try testing.expect(seen.with_open_row <= seeds.count / 50);
        }
    }.run);
}

test "query: the statements for ranges of every seed have the answers of sqlite3" {
    try forEach(struct {
        fn run(_: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions are lazy in other places, and read some numbers in another way.
            if (is_old) return;
            var seen: SeenAnswers = .{};
            for (0..seeds.count) |seed| {
                var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                var log: Io.Writer.Allocating = .init(arena);
                errdefer std.debug.print("{s}", .{log.written()});
                try compareScript(arena, space, sqlite3, seed, try query_gen.generateRanges(arena, seed), &seen, &log.writer);
            }
            errdefer std.debug.print("{any}\n", .{seen});
            try testing.expectEqual(query_gen.range_count * seeds.count, seen.with_rows + seen.without_rows);
            // The comparison means little if an index is hardly ever used, or never finds anything.
            try testing.expect(seen.with_index > query_gen.range_count * seeds.count / 3);
            try testing.expect(seen.with_index_and_rows > query_gen.range_count * seeds.count / 5);
            try testing.expect(seen.ordered_with_rows > 5 * seeds.count);
            try testing.expect(seen.ordered_and_limited > seeds.count);
            try testing.expect(seen.with_open_row <= seeds.count / 50);
        }
    }.run);
}

test "query: the statements on WITHOUT ROWID tables of every seed have the answers of sqlite3" {
    try forEach(struct {
        fn run(_: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions are lazy in other places, and read some numbers in another way.
            if (is_old) return;
            var seen: SeenAnswers = .{};
            for (0..seeds.count) |seed| {
                var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                var log: Io.Writer.Allocating = .init(arena);
                errdefer std.debug.print("{s}", .{log.written()});
                try compareScript(arena, space, sqlite3, seed, try query_gen.generateKeyed(arena, seed), &seen, &log.writer);
            }
            errdefer std.debug.print("{any}\n", .{seen});
            try testing.expectEqual(query_gen.keyed_count * seeds.count, seen.with_rows + seen.without_rows);
            // The comparison means little if the primary key or an index is hardly ever used, or never finds anything.
            try testing.expect(seen.with_index > query_gen.keyed_count * seeds.count / 3);
            try testing.expect(seen.with_index_and_rows > query_gen.keyed_count * seeds.count / 5);
            try testing.expect(seen.ordered_with_rows > 5 * seeds.count);
            try testing.expect(seen.ordered_and_limited > seeds.count);
            try testing.expectEqual(0, seen.with_open_row);
        }
    }.run);
}

test "query: the joins by indexes of every seed have the answers of sqlite3" {
    try forEach(struct {
        fn run(_: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions are lazy in other places, and read some numbers in another way.
            if (is_old) return;
            var seen: SeenAnswers = .{};
            for (0..seeds.count) |seed| {
                var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                var log: Io.Writer.Allocating = .init(arena);
                errdefer std.debug.print("{s}", .{log.written()});
                try compareScript(arena, space, sqlite3, seed, try query_gen.generateIndexedJoins(arena, seed), &seen, &log.writer);
            }
            errdefer std.debug.print("{any}\n", .{seen});
            try testing.expectEqual(query_gen.indexed_join_count * seeds.count, seen.with_rows + seen.without_rows);
            // The comparison means little if an index is hardly ever used, or never finds anything.
            try testing.expect(seen.with_index > query_gen.indexed_join_count * seeds.count / 3);
            try testing.expect(seen.with_index_and_rows > query_gen.indexed_join_count * seeds.count / 5);
            try testing.expect(seen.of_three_tables > 2 * seeds.count);
            try testing.expect(seen.left_longer > seeds.count);
            try testing.expect(seen.ordered_with_rows > 3 * seeds.count);
            try testing.expect(seen.ordered_and_limited > seeds.count / 2);
            try testing.expect(seen.reordered_with_rows > seeds.count / 2);
            try testing.expectEqual(0, seen.with_open_row);
        }
    }.run);
}

/// How many statements had each kind of answer.
/// What the answers to the statements of some seeds were like.
pub const SeenAnswers = struct {
    with_rows: usize = 0,
    without_rows: usize = 0,
    refused_at_start: usize = 0,
    refused_later: usize = 0,
    /// How many of `with_rows` have a `LIMIT`.
    limited_with_rows: usize = 0,
    /// How many of `refused_later` have a `LIMIT` or `OFFSET` that is not an integer.
    refused_limit: usize = 0,
    /// How many statements with an `ORDER BY` gave more than one row.
    ordered_with_rows: usize = 0,
    /// How many of `ordered_with_rows` have a `LIMIT`.
    ordered_and_limited: usize = 0,
    /// How many of `with_rows` have a `DISTINCT`.
    distinct_with_rows: usize = 0,
    /// How many of `distinct_with_rows` have fewer rows than without the `DISTINCT`.
    distinct_shorter: usize = 0,
    /// How many of `with_rows` have a condition that limits the rowid.
    rowid_with_rows: usize = 0,
    /// How many of `rowid_with_rows` have fewer rows than without that condition.
    rowid_shorter: usize = 0,
    /// How many of `with_rows` have an aggregate function.
    aggregated: usize = 0,
    /// How many of `refused_later` have one, such as a sum that does not fit.
    aggregate_refused: usize = 0,
    /// How many of `refused_at_start` have one where there can be none, or one with the wrong number of arguments.
    misused: usize = 0,
    /// How many of `with_rows` have a `GROUP BY`.
    grouped: usize = 0,
    /// How many of `grouped` gave more than one row.
    grouped_with_rows: usize = 0,
    /// How many of `with_rows` have a `HAVING`.
    having_with_rows: usize = 0,
    /// How many statements with a `HAVING` have more rows without it.
    having_shorter: usize = 0,
    /// How many of `with_rows` have a `group_concat`.
    joined: usize = 0,
    /// How many of `joined` have one with a `DISTINCT`.
    joined_distinct: usize = 0,
    /// How many of `with_rows` join three tables.
    of_three_tables: usize = 0,
    /// How many of `with_rows` have more rows than with a `JOIN` in the place of each `LEFT JOIN`.
    left_longer: usize = 0,
    /// How many of `with_rows` have a `RIGHT` or `FULL JOIN`, and more rows than without the rows that never matched.
    right_longer: usize = 0,
    /// How many of `with_rows` have a `USING` or a `NATURAL JOIN`.
    shared_with_rows: usize = 0,
    /// How many statements were made for using an index, and read fewer pages than `Query.without_index`.
    with_index: usize = 0,
    /// How many of `with_index` gave rows.
    with_index_and_rows: usize = 0,
    /// How many of `with_rows` read the tables in another order than the written one.
    reordered_with_rows: usize = 0,
    /// How many of `with_rows` combine several `SELECT`s, and have fewer rows than with only `UNION ALL`.
    combined_shorter: usize = 0,
    /// How many were compared without what depends on a row that sqlite3 leaves open, because the rest of the answers differed. Less than 1
    /// in 20,000, so many of these are a mistake.
    with_open_row: usize = 0,
};

/// Makes the database of `script` and compares the answers to its statements, all with one sqlite3 process. If one differs, writes
/// `seed`, the statement, and both answers to `log`.
pub fn compareScript(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, seed: u64, script: query_gen.Script, seen: *SeenAnswers, log: *Io.Writer) !void {
    errdefer log.print("seed: {d}\n", .{seed}) catch {}; // Do not hide the original error.
    var list: std.ArrayList(statements.Statement) = .empty;
    try list.append(arena, .{ .sql = script.setup, .columns = 0 });
    for (script.queries, 0..) |query, n| {
        // For the same reason as in `compare`, sqlite3 puts the rows into a table.
        var table: Io.Writer.Allocating = .init(arena);
        for (0..query.column_count) |i| try table.writer.print("{s}c{d}", .{ if (i == 0) "" else ", ", i });
        try list.append(arena, .{ .sql = try std.fmt.allocPrint(arena, "CREATE TEMP TABLE answer{d}({s})", .{ n, table.written() }), .columns = 0 });
        try list.append(arena, .{ .sql = try std.fmt.allocPrint(arena, "INSERT INTO answer{d} {s}", .{ n, query.sql }), .columns = 0 });
        try list.append(arena, .{ .sql = try std.fmt.allocPrint(arena, "SELECT * FROM answer{d} ORDER BY rowid", .{n}), .columns = query.column_count });
    }
    const database = try std.fmt.allocPrint(arena, "seed-{d}.db", .{seed});
    const answers = try statements.run(arena, space, sqlite3, database, list.items, log);
    if (answers[0].refusal) |refusal| {
        try log.print("{s}\nsqlite3: {s}\n", .{ script.setup, refusal });
        return error.SetupRefused;
    }

    var opened: Opened = undefined;
    try opened.init(space, database);
    defer opened.deinit();
    for (script.queries, 0..) |query, n| {
        const made, const inserted, const stored = answers[1 + 3 * n ..][0..3].*;
        try testing.expectEqual(null, made.refusal);
        try testing.expectEqual(null, stored.refusal);
        const outcome = try answer(arena, opened.db, query.sql);
        const rows, const found = if (query.is_combined) .{ try withoutLooks(arena, stored.rows), try withoutLooks(arena, outcome.rows) } else .{ stored.rows, outcome.rows };
        const alike: Outcome = .{ .column_count = outcome.column_count, .rows = found, .refusal = outcome.refusal };
        const compared = if (query.is_ordered) expectSameOrder(arena, rows, inserted.refusal, alike) else expectSameAnswer(arena, rows, inserted.refusal, alike);
        const asked: Asked = .{ .sql = query.sql };
        if (compared) |_| {} else |difference| if (compareWithoutOpenRow(arena, space, sqlite3, database, opened.db, asked, asked, query.is_ordered, difference, log)) |_| {
            seen.with_open_row += 1;
        } else |err| {
            try log.print("{t}\nsql: {s}\nsqlite3: {?s}\n", .{ err, query.sql, inserted.refusal });
            const format = if (query.is_ordered) &formatRows else &sorted;
            for (try format(arena, stored.rows)) |line| try log.print("  {s}\n", .{line});
            try log.print("azito: {?t}\n", .{outcome.refusal});
            for (try format(arena, outcome.rows)) |line| try log.print("  {s}\n", .{line});
            return err;
        }
        const kind = if (outcome.column_count == null)
            &seen.refused_at_start
        else if (outcome.refusal != null)
            &seen.refused_later
        else if (outcome.rows.len > 0)
            &seen.with_rows
        else
            &seen.without_rows;
        kind.* += 1;
        if (query.table_count == 3 and outcome.rows.len > 0 and outcome.refusal == null) seen.of_three_tables += 1;
        if (query.has_shared_columns and outcome.rows.len > 0 and outcome.refusal == null) seen.shared_with_rows += 1;
        if (query.has_left_join and outcome.rows.len > 0 and outcome.refusal == null) {
            const without = try std.mem.replaceOwned(u8, arena, query.sql, " LEFT JOIN ", " JOIN ");
            if ((try answer(arena, opened.db, without)).rows.len < outcome.rows.len) seen.left_longer += 1;
        }
        if (query.has_right_join and outcome.rows.len > 0 and outcome.refusal == null) {
            const without_right = try std.mem.replaceOwned(u8, arena, query.sql, " RIGHT JOIN ", " JOIN ");
            const without = try std.mem.replaceOwned(u8, arena, without_right, " FULL JOIN ", " LEFT JOIN ");
            if ((try answer(arena, opened.db, without)).rows.len < outcome.rows.len) seen.right_longer += 1;
        }
        if (query.has_limit and outcome.rows.len > 0 and outcome.refusal == null) seen.limited_with_rows += 1;
        if (query.is_ordered and outcome.rows.len > 1 and outcome.refusal == null) {
            seen.ordered_with_rows += 1;
            if (query.has_limit) seen.ordered_and_limited += 1;
        }
        if (query.is_distinct and outcome.rows.len > 0 and outcome.refusal == null) {
            seen.distinct_with_rows += 1;
            const without = try std.mem.replaceOwned(u8, arena, query.sql, "SELECT DISTINCT ", "SELECT ");
            if ((try answer(arena, opened.db, without)).rows.len > outcome.rows.len) seen.distinct_shorter += 1;
        }
        if (query.is_combined and outcome.rows.len > 0 and outcome.refusal == null) {
            var without = query.sql;
            for ([_][]const u8{ " UNION SELECT ", " INTERSECT SELECT ", " EXCEPT SELECT " }) |operator| without = try std.mem.replaceOwned(u8, arena, without, operator, " UNION ALL SELECT ");
            if ((try answer(arena, opened.db, without)).rows.len > outcome.rows.len) seen.combined_shorter += 1;
        }
        if (query.rowid_condition) |condition| if (outcome.rows.len > 0 and outcome.refusal == null) {
            seen.rowid_with_rows += 1;
            const without = try std.mem.replaceOwned(u8, arena, query.sql, condition, "1");
            if ((try answer(arena, opened.db, without)).rows.len > outcome.rows.len) seen.rowid_shorter += 1;
        };
        if (query.is_grouped and outcome.rows.len > 0 and outcome.refusal == null) {
            seen.grouped += 1;
            if (outcome.rows.len > 1) seen.grouped_with_rows += 1;
        }
        if (query.having) |condition| if (outcome.refusal == null) {
            if (outcome.rows.len > 0) seen.having_with_rows += 1;
            const without = try std.mem.replaceOwned(u8, arena, query.sql, try std.fmt.allocPrint(arena, " HAVING {s}", .{condition}), "");
            if ((try answer(arena, opened.db, without)).rows.len > outcome.rows.len) seen.having_shorter += 1;
        };
        if (query.has_aggregate and outcome.column_count != null) {
            if (outcome.refusal != null) seen.aggregate_refused += 1 else if (outcome.rows.len > 0) seen.aggregated += 1;
        }
        if (outcome.rows.len > 0 and outcome.refusal == null) {
            if (std.ascii.findIgnoreCase(query.sql, "group_concat(") != null) seen.joined += 1;
            if (std.ascii.findIgnoreCase(query.sql, "group_concat(DISTINCT ") != null) seen.joined_distinct += 1;
        }
        if (query.is_misused and outcome.column_count == null) seen.misused += 1;
        if (query.without_index) |without| {
            const expected = try answer(arena, opened.db, without);
            errdefer log.print("another answer without an index\nsql: {s}\n", .{query.sql}) catch {};
            try testing.expectEqual(expected.refusal, outcome.refusal);
            // If the tables stay in the same order, an index does not even change the order of the rows.
            const has_same_order = query.keeps_table_order or query.is_ordered;
            if (has_same_order) try testing.expectEqualDeep(expected.rows, outcome.rows) else try testing.expectEqualDeep(try sorted(arena, expected.rows), try sorted(arena, outcome.rows));
            // With room for all pages, it does not show how often a table of a join is read.
            const options: azito.Database.Options = if (query.table_count > 1) .{ .cache_pages = 12 } else .{};
            if (!query.keeps_table_order) {
                const statement = try opened.db.prepare(query.sql);
                defer statement.deinit();
                // A `CROSS JOIN` has the same rows in each order of the tables, and with none of them are fewer tables read as a whole.
                const written_count = countWholeTables(&statement.plan);
                var fewest = written_count;
                for (query.in_every_order) |other_sql| {
                    errdefer log.print("another answer than in this order: {s}\n", .{other_sql}) catch {};
                    const other = try answer(arena, opened.db, other_sql);
                    try testing.expectEqual(other.refusal, outcome.refusal);
                    if (query.is_ordered) try testing.expectEqualDeep(other.rows, outcome.rows) else try testing.expectEqualDeep(try sorted(arena, other.rows), try sorted(arena, outcome.rows));
                    const other_statement = try opened.db.prepare(other_sql);
                    defer other_statement.deinit();
                    try testing.expectEqual(null, other_statement.plan.reordered);
                    fewest = @min(fewest, countWholeTables(&other_statement.plan));
                }
                errdefer log.print("not the order with the fewest whole tables, which are {d}\n", .{fewest}) catch {};
                if (hasFunctionInWhere(query.in_every_order[0]) or fewest == written_count) {
                    try testing.expectEqual(null, statement.plan.reordered);
                } else try testing.expectEqual(fewest, countWholeTables(statement.plan.reordered orelse return error.NotReordered));
                if (outcome.rows.len > 0 and statement.plan.reordered != null) seen.reordered_with_rows += 1;
            }
            if (try countPagesOf(&opened, query.sql, options) < try countPagesOf(&opened, without, options)) {
                seen.with_index += 1;
                if (outcome.rows.len > 0) seen.with_index_and_rows += 1;
            }
        }
        if (outcome.refusal) |err| if (err == error.DatatypeMismatch) {
            seen.refused_limit += 1;
        };
    }
    try space.dir.deleteFile(space.io, database);
}

/// Returns the same values for all that `1`, `1.0`, or any collation of sqlite3 takes for the same: an integer for a whole number, and text in lower case without spaces at the end.
pub fn withoutLooks(arena: Allocator, rows: []const []const statements.Value) ![]const []const statements.Value {
    const result = try arena.alloc([]const statements.Value, rows.len);
    for (result, rows) |*to, row| {
        const copy = try arena.dupe(statements.Value, row);
        for (copy) |*value| switch (value.*) {
            .real => |bits| {
                const real: f64 = @bitCast(bits);
                // 2^63 is the first one that does not fit.
                if (@trunc(real) == real and real >= -0x1p63 and real < 0x1p63) value.* = .{ .integer = @trunc(real) };
            },
            .text => |text| value.* = .{ .text = try std.ascii.allocLowerString(arena, std.mem.trimEnd(u8, text, " ")) },
            .null, .integer, .blob => {},
        };
        to.* = copy;
    }
    return result;
}

/// Whether the `WHERE` of a statement of `query_gen.generateIndexedJoins` has a function, a `LIKE`, or a `GLOB`. The names of functions are in lower case there, and no other word with a parenthesis is.
fn hasFunctionInWhere(sql: []const u8) bool {
    const start = std.mem.find(u8, sql, " WHERE ").?;
    const end = std.mem.find(u8, sql, " GROUP BY ") orelse std.mem.find(u8, sql, " ORDER BY ") orelse sql.len;
    const where = sql[start..end];
    for (where[1..], where[0 .. where.len - 1]) |byte, before| if (byte == '(' and std.ascii.isLower(before)) return true;
    return std.mem.find(u8, where, " LIKE ") != null or std.mem.find(u8, where, " GLOB ") != null;
}

/// How many tables of a join the conditions find no rows of.
fn countWholeTables(plan: *const azito.query.Plan) usize {
    var count: usize = 0;
    for (plan.source.conditions.by_table) |*table| count += @intFromBool(table.searches.len == 0 and table.lookup == null and table.index == null);
    return count;
}

/// Never grows memory in place. Whether that works depends on what is beside it, and then another number of rows fits in the same budget each time.
pub fn steadyAllocator() testing.FailingAllocator {
    return .init(testing.allocator, .{ .resize_fail_index = 0 });
}

/// How many pages azito reads for `sql` if none of them is in its cache, besides those that it reads to open the file.
fn countPages(opened: *Opened, sql: []const u8) !u64 {
    return countPagesOf(opened, sql, .{});
}

pub fn countPagesOf(opened: *Opened, sql: []const u8, options: azito.Database.Options) !u64 {
    var counted: azito.FaultStorage = .init(testing.allocator, .{ .n = std.math.maxInt(u64), .options = .{ .op = .read } });
    const file = try counted.wrap(try opened.files.openReadOnly());
    defer file.close();
    var steady = steadyAllocator();
    const db: *azito.Database = try .open(steady.allocator(), file, options);
    defer db.close();
    const before = counted.count;
    var rows = try db.query(sql);
    defer rows.deinit();
    while (try rows.next()) |_| {}
    // One more for the header of the file.
    return counted.count - before - 1;
}

/// A statement with the values of its variables.
pub const Asked = struct { sql: []const u8, parameters: []const statements.Parameter = &.{} };

/// Compares the answers to one statement once more after they had a `difference`, now without the values that sqlite3 leaves open.
/// Returns `difference` if there is no such value, or if it is about a refusal. `by_sqlite3` and `by_azito` are the same statement, but the
/// constants of one can be variables in the other.
pub fn compareWithoutOpenRow(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, database: []const u8, db: *azito.Database, by_sqlite3: Asked, by_azito: Asked, is_ordered: bool, difference: anyerror, log: *Io.Writer) !void {
    switch (difference) {
        error.AnotherRow, error.AnotherRowCount, error.AnotherOrder => {},
        else => return difference,
    }
    const expected_question = try open_row.read(arena, by_sqlite3.sql) orelse return difference;
    const question = try open_row.read(arena, by_azito.sql) orelse return difference;
    const expected_parameters = try numbered(arena, expected_question.select.variables, by_sqlite3.parameters);
    const parameters = try numbered(arena, question.select.variables, by_azito.parameters);
    const checks = try statements.run(arena, space, sqlite3, database, &.{
        .{ .sql = try expected_question.check(arena), .columns = expected_question.values.len, .parameters = expected_parameters },
        .{ .sql = try question.check(arena), .columns = question.values.len, .parameters = parameters },
    }, log);
    const expected_rest = try expected_question.rest(arena, try flagsOf(arena, checks[0])) orelse return difference;
    const rest = try question.rest(arena, try flagsOf(arena, checks[1])) orelse return difference;

    var prepared = try db.prepare(rest.sql);
    defer prepared.deinit();
    for (by_azito.parameters, parameters) |given, parameter| {
        const number = try std.fmt.parseInt(usize, parameter.name[1..], 10);
        // What was taken out can have had the last variables.
        if (number <= prepared.select.variables.count) try prepared.bind(number, .fromRecord(given.value, .utf8));
    }
    const outcome = try collect(arena, if (prepared.query()) |rows| rows else |err| switch (err) {
        error.StatementRunning => |e| return e,
        else => |e| e,
    });

    var columns: Io.Writer.Allocating = .init(arena);
    const column_count = outcome.column_count orelse return difference;
    for (0..column_count) |i| try columns.writer.print("{s}c{d}", .{ if (i == 0) "" else ", ", i });
    const answers = try statements.run(arena, space, sqlite3, database, &.{
        .{ .sql = try std.fmt.allocPrint(arena, "CREATE TEMP TABLE answer({s})", .{columns.written()}), .columns = 0 },
        .{ .sql = try std.fmt.allocPrint(arena, "INSERT INTO answer {s}", .{expected_rest.sql}), .columns = 0, .parameters = expected_parameters },
        .{ .sql = "SELECT * FROM answer ORDER BY rowid", .columns = column_count },
    }, log);
    const made, const inserted, const stored = answers[0..3].*;
    for ([_]?[]const u8{ made.refusal, stored.refusal }) |refusal| try testing.expectEqual(null, refusal);
    const expectSame = if (is_ordered and expected_rest.keeps_order and rest.keeps_order) &expectSameOrder else &expectSameAnswer;
    try expectSame(arena, stored.rows, inserted.refusal, outcome);
}

/// Reads the answer to `open_row.Question.check`.
fn flagsOf(arena: Allocator, found: statements.Answer) ![]const bool {
    try testing.expectEqual(null, found.refusal);
    try testing.expectEqual(1, found.rows.len);
    const flags = try arena.alloc(bool, found.rows[0].len);
    for (flags, found.rows[0]) |*flag, value| flag.* = value.integer == 1;
    return flags;
}

/// Returns `parameters` with the number of each variable after a `?` in the place of its name.
fn numbered(arena: Allocator, variables: azito.sql_expression.Variables, parameters: []const statements.Parameter) ![]const statements.Parameter {
    const result = try arena.dupe(statements.Parameter, parameters);
    for (result) |*parameter| {
        if (parameter.name[0] == '?') continue;
        parameter.name = try std.fmt.allocPrint(arena, "?{d}", .{variables.find(parameter.name) orelse return error.UnknownVariable});
    }
    return result;
}

/// Unlike `compare`, this does not accept that azito does not support a statement. The order of the rows can be another one.
pub fn expectSameAnswer(arena: Allocator, rows: []const []const statements.Value, refusal: ?[]const u8, outcome: Outcome) !void {
    if (outcome.refusal) |err| return if (err == error.Unsupported) err else expectReason(err, refusal);
    if (refusal != null) return error.NotRefusedByAzito;
    const expected = try sorted(arena, rows);
    const found = try sorted(arena, outcome.rows);
    if (expected.len != found.len) return error.AnotherRowCount;
    for (expected, found) |a, b| if (!std.mem.eql(u8, a, b)) return error.AnotherRow;
}

/// Like `expectSameAnswer`, but for a statement whose `ORDER BY` leaves only one possible order.
pub fn expectSameOrder(arena: Allocator, rows: []const []const statements.Value, refusal: ?[]const u8, outcome: Outcome) !void {
    try expectSameAnswer(arena, rows, refusal, outcome);
    if (outcome.refusal != null) return;
    for (try formatRows(arena, rows), try formatRows(arena, outcome.rows)) |a, b| if (!std.mem.eql(u8, a, b)) return error.AnotherOrder;
}

test "query: a statement that azito does not support fails the comparison of a seed" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            const supported: query_gen.Query = .{ .sql = "SELECT a FROM t", .column_count = 1 };
            const unsupported: query_gen.Query = .{ .sql = "SELECT json_group_array(a) FROM t GROUP BY a", .column_count = 1 };
            const setup = "CREATE TABLE t(a);\nINSERT INTO t VALUES (1), (1);\n";
            var seen: SeenAnswers = .{};
            var log: Io.Writer.Allocating = .init(arena);
            try compareScript(arena, space, sqlite3, 1, .{ .setup = setup, .queries = &.{supported} }, &seen, &log.writer);
            try testing.expectEqualStrings("", log.written());
            try testing.expectEqual(1, seen.with_rows);

            const result = compareScript(arena, space, sqlite3, 77, .{ .setup = setup, .queries = &.{ supported, unsupported } }, &seen, &log.writer);
            try testing.expectError(error.Unsupported, result);
            errdefer std.debug.print("{s}", .{log.written()});
            for ([_][]const u8{ "seed: 77\n", "sql: SELECT json_group_array(a) FROM t GROUP BY a\n" }) |part| try testing.expect(std.mem.find(u8, log.written(), part) != null);
            try testing.expect(std.mem.find(u8, log.written(), supported.sql) == null);
        }
    }.run);
}

test "query: the comparison of a seed accepts another order of the rows, but no other difference" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const one: []const statements.Value = &.{.{ .integer = 1 }};
    const two: []const statements.Value = &.{.{ .integer = 2 }};
    const real: []const statements.Value = &.{.{ .real = @bitCast(@as(f64, 1)) }};
    const found: Outcome = .{ .column_count = 1, .rows = &.{ one, two, one } };
    try expectSameAnswer(arena, &.{ one, one, two }, null, found);
    try testing.expectError(error.AnotherRow, expectSameAnswer(arena, &.{ one, two, two }, null, found));
    try testing.expectError(error.AnotherRow, expectSameAnswer(arena, &.{ one, two, real }, null, found));
    const values = [_]statements.Value{ .null, .{ .integer = 0 }, .{ .real = 0 }, .{ .real = 1 << 63 }, .{ .text = "a" }, .{ .text = "b" }, .{ .text = "\x00" }, .{ .blob = "a" }, .{ .blob = "b" } };
    for (values, 0..) |a, i| for (values, 0..) |b, j| {
        const result = expectSameAnswer(arena, &.{&.{a}}, null, .{ .column_count = 1, .rows = &.{&.{b}} });
        if (i == j) try result else try testing.expectError(error.AnotherRow, result);
    };
    try testing.expectError(error.AnotherRowCount, expectSameAnswer(arena, &.{ one, two }, null, found));
    try testing.expectError(error.NotRefusedByAzito, expectSameAnswer(arena, &.{}, "Error near line 1: integer overflow", found));
    try expectSameAnswer(arena, &.{}, "Error near line 1: integer overflow", .{ .refusal = error.IntegerOverflow });
}

test "query: the comparison of a seed does not accept another order of the rows if there is an ORDER BY" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const one: []const statements.Value = &.{.{ .integer = 1 }};
    const two: []const statements.Value = &.{.{ .integer = 2 }};
    const found: Outcome = .{ .column_count = 1, .rows = &.{ one, two } };
    try expectSameOrder(arena, &.{ one, two }, null, found);
    try testing.expectError(error.AnotherOrder, expectSameOrder(arena, &.{ two, one }, null, found));
    try testing.expectError(error.AnotherRowCount, expectSameOrder(arena, &.{one}, null, found));
    try testing.expectError(error.NotRefusedByAzito, expectSameOrder(arena, &.{}, "Error near line 1: integer overflow", found));
    try expectSameOrder(arena, &.{}, "Error near line 1: integer overflow", .{ .refusal = error.IntegerOverflow });
}

test "query: the comparison of a seed leaves out what depends on an open row, but nothing else" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "open.db",
                \\CREATE TABLE t(a, n);
                \\INSERT INTO t VALUES (1, 5), (2, 5), (3, 4), (4, 7);
                \\CREATE TABLE looks(id INTEGER PRIMARY KEY, g TEXT COLLATE nocase, n);
                \\INSERT INTO looks VALUES (1, 'x', 1), (2, 'X', 2), (3, 'y', 3);
                \\CREATE TABLE ties(id INTEGER PRIMARY KEY, a, b);
                \\INSERT INTO ties VALUES (1, 1, 5), (2, 1, 5), (3, 2, 4);
            );
            var opened: Opened = undefined;
            try opened.init(space, "open.db");
            defer opened.deinit();
            const three: []const statements.Parameter = &.{ .{ .name = "?1", .value = .{ .integer = 3 } }, .{ .name = ":v", .value = .{ .integer = 1 } } };
            const four: []const statements.Parameter = &.{.{ .name = "?1", .value = .{ .integer = 4 } }};
            const Case = struct { Asked, Asked, ?anyerror };
            for ([_]Case{
                // Two rows have the largest value, so `a` can be 1 or 2.
                .{ .{ .sql = "SELECT a, max(n), count(*) FROM t WHERE a <= 3" }, .{ .sql = "SELECT a, max(n), count(*) FROM t WHERE a <= 3" }, null },
                .{ .{ .sql = "SELECT a, max(n), count(*) FROM t WHERE a <= 3" }, .{ .sql = "SELECT a + 1, max(n), count(*) FROM t WHERE a <= 3" }, null },
                // Another difference is still one.
                .{ .{ .sql = "SELECT a, max(n), count(*) FROM t WHERE a <= 3" }, .{ .sql = "SELECT a, max(n), count(*) + 1 FROM t WHERE a <= 3" }, error.AnotherRow },
                .{ .{ .sql = "SELECT a, max(n) FROM t WHERE a <= 3 HAVING count(*) > 1" }, .{ .sql = "SELECT a, max(n) FROM t WHERE a <= 3 HAVING count(*) > 5" }, error.AnotherRowCount },
                .{ .{ .sql = "SELECT a, max(n) FROM t GROUP BY n ORDER BY n" }, .{ .sql = "SELECT a, max(n) FROM t GROUP BY n ORDER BY n DESC" }, error.AnotherOrder },
                // Only one row has the largest value, or nothing depends on the row.
                .{ .{ .sql = "SELECT a, max(n) FROM t" }, .{ .sql = "SELECT a, max(n) FROM t" }, error.AnotherRow },
                .{ .{ .sql = "SELECT max(n) FROM t WHERE a <= 3" }, .{ .sql = "SELECT max(n) FROM t WHERE a <= 3" }, error.AnotherRow },
                .{ .{ .sql = "SELECT a, count(*) FROM t" }, .{ .sql = "SELECT a, count(*) FROM t" }, error.AnotherRow },
                // One row has the largest `id`, so only the look of `g` is open.
                .{ .{ .sql = "SELECT id, g, max(id) FROM looks GROUP BY g" }, .{ .sql = "SELECT id, g || '', max(id) FROM looks GROUP BY g" }, null },
                .{ .{ .sql = "SELECT id, max(id) FROM looks GROUP BY g" }, .{ .sql = "SELECT id + 1, max(id) FROM looks GROUP BY g" }, error.AnotherRow },
                .{ .{ .sql = "SELECT id, g, max(id) FROM looks GROUP BY g" }, .{ .sql = "SELECT id + 1, g, max(id) FROM looks GROUP BY g" }, error.AnotherRow },
                .{ .{ .sql = "SELECT g, max(id) FROM looks GROUP BY g HAVING id > 2" }, .{ .sql = "SELECT g, max(id) FROM looks GROUP BY g HAVING id > 1" }, error.AnotherRowCount },
                .{ .{ .sql = "SELECT g, max(id) FROM looks GROUP BY g ORDER BY n" }, .{ .sql = "SELECT g, max(id) FROM looks GROUP BY g ORDER BY n DESC" }, error.AnotherOrder },
                // Two rows have the largest `b`, but both have the same `a`.
                .{ .{ .sql = "SELECT id, a, max(b) FROM ties GROUP BY a" }, .{ .sql = "SELECT id + 1, a, max(b) FROM ties GROUP BY a" }, null },
                .{ .{ .sql = "SELECT a, max(b) FROM ties GROUP BY a" }, .{ .sql = "SELECT a + 1, max(b) FROM ties GROUP BY a" }, error.AnotherRow },
                .{ .{ .sql = "SELECT id, a, max(b) FROM ties GROUP BY a" }, .{ .sql = "SELECT id, a + 1, max(b) FROM ties GROUP BY a" }, error.AnotherRow },
                .{ .{ .sql = "SELECT id, max(b) FROM ties GROUP BY a HAVING a > 1" }, .{ .sql = "SELECT id, max(b) FROM ties GROUP BY a HAVING a > 0" }, error.AnotherRowCount },
                .{ .{ .sql = "SELECT id, a, max(b) FROM ties" }, .{ .sql = "SELECT id, a + 1, max(b) FROM ties" }, error.AnotherRow },
                // The last variable is only in the part that is left out.
                .{ .{ .sql = "SELECT a, max(n) FROM t WHERE a <= 3 HAVING a > 1" }, .{ .sql = "SELECT a, max(n) FROM t WHERE a <= ?1 HAVING a > :v", .parameters = three }, null },
                .{ .{ .sql = "SELECT a, max(n) FROM t WHERE a <= ?1 HAVING a > :v", .parameters = three }, .{ .sql = "SELECT a, max(n) FROM t WHERE a <= ?1 HAVING a > :v", .parameters = three }, null },
                // A wrong value is a difference.
                .{ .{ .sql = "SELECT a, max(n) FROM t WHERE a <= 3" }, .{ .sql = "SELECT a, max(n) FROM t WHERE a <= ?1", .parameters = four }, error.AnotherRow },
            }) |case| {
                const by_sqlite3, const by_azito, const expected = case;
                var log: Io.Writer.Allocating = .init(arena);
                errdefer std.debug.print("{s}sqlite3: {s}\nazito: {s}\n", .{ log.written(), by_sqlite3.sql, by_azito.sql });
                const result = compareWithoutOpenRow(arena, space, sqlite3, "open.db", opened.db, by_sqlite3, by_azito, true, error.AnotherRow, &log.writer);
                if (expected) |err| try testing.expectError(err, result) else try result;
            }
            // What only one of the two refuses is always a difference.
            var log: Io.Writer.Allocating = .init(arena);
            const open: Asked = .{ .sql = "SELECT a, max(n) FROM t WHERE a <= 3" };
            for ([_]anyerror{ error.NotRefused, error.NotRefusedByAzito, error.RefusedForAnotherReason }) |difference| {
                try testing.expectError(difference, compareWithoutOpenRow(arena, space, sqlite3, "open.db", opened.db, open, open, true, difference, &log.writer));
            }
        }
    }.run);
}
