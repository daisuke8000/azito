//! Compares statements that combine several `SELECT`s with the real sqlite3.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;
const azito = @import("azito");
const Opened = @import("database_tests.zig").Opened;
const forEach = @import("evaluate_tests.zig").forEach;
const oracle = @import("sqlite3.zig");
const query_gen = @import("query_gen.zig");
const query_tests = @import("query_tests.zig");
const seeds = @import("seeds.zig");
const statements = @import("statements.zig");
const Workspace = @import("workspace.zig").Workspace;
const answer = query_tests.answer;
const collect = query_tests.collect;
const compare = query_tests.compare;
const create = query_tests.create;

/// Equal values that look different, and columns of every affinity.
pub const combined_tables =
    \\CREATE TABLE t(id INTEGER PRIMARY KEY, n INT, s TEXT, c TEXT COLLATE NOCASE, r REAL, v);
    \\INSERT INTO t VALUES (1,5,'5','Ab',1.0,5),(2,NULL,NULL,NULL,NULL,NULL),(3,'abc','abc','AB',1.5,'5'),(4,7,'05','b',9007199254740992.0,5.0),(5,5,'5.0','ab',2,x'35'),(6,9007199254740993,'7','B',-0.0,9007199254740993);
    \\CREATE INDEX t_n ON t(n);
    \\CREATE TABLE a(id INTEGER PRIMARY KEY, k INT, x TEXT);
    \\INSERT INTO a VALUES (1,1,'p'),(2,2,'q'),(3,NULL,'r'),(4,1,'P');
    \\CREATE TABLE b(id INTEGER PRIMARY KEY, k INT, y TEXT);
    \\INSERT INTO b VALUES (1,1,'p'),(2,1,'pp'),(3,3,'Q'),(4,NULL,'n');
    \\CREATE INDEX b_k ON b(k);
    \\
;

test "compound: well-known differences have the answers of sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "combined.db", combined_tables);
            var opened: Opened = undefined;
            try opened.init(space, "combined.db");
            defer opened.deinit();
            // Without an `ORDER BY`, sqlite3 happens to give the rows of all but `UNION ALL` in the order of their columns.
            _ = try compare(arena, space, sqlite3, "combined.db", opened.db, &.{
                "SELECT s FROM t UNION SELECT c FROM t",
                "SELECT 'AB' INTERSECT SELECT c FROM t",
                "SELECT 9007199254740993 UNION SELECT 9007199254740992.0",
                "SELECT '5' UNION SELECT 5 UNION SELECT x'35' UNION SELECT NULL UNION SELECT NULL",
                "SELECT 1 UNION ALL SELECT 2 INTERSECT SELECT 2",
                "SELECT 1 UNION SELECT 1 UNION ALL SELECT 1",
                "SELECT r FROM t WHERE id=5 UNION ALL SELECT n FROM t WHERE id=1",
                "SELECT n FROM t UNION ALL SELECT k FROM a ORDER BY k DESC LIMIT 3",
                "SELECT 3 AS a UNION ALL SELECT 1 AS b ORDER BY b",
                // sqlite3 reads `b` in the order of its index without the `NOT INDEXED`.
                "SELECT k FROM a UNION ALL SELECT k FROM b NOT INDEXED LIMIT 2 OFFSET 3",
                "SELECT x, id FROM a EXCEPT SELECT y, id FROM b",
                "SELECT k FROM a INTERSECT SELECT k FROM b LIMIT 1 OFFSET 1",
                "SELECT v FROM t UNION SELECT r FROM t WHERE id < 6 EXCEPT SELECT n FROM t WHERE id > 2",
                "SELECT k, count(*) FROM a GROUP BY k UNION SELECT k, 1 FROM b",
                "SELECT max(id) FROM a UNION SELECT count(*) + 1 FROM b UNION ALL SELECT DISTINCT 1 FROM t",
                "SELECT a.x, b.y FROM a JOIN b USING (k) UNION SELECT x, x FROM a LEFT JOIN b USING (id) WHERE b.k IS NULL",
                // These are refused.
                "SELECT n FROM t UNION ALL SELECT k FROM a ORDER BY n+1",
                "SELECT n FROM t UNION ALL SELECT k FROM a ORDER BY id",
                "SELECT 1 UNION SELECT 1, 2",
                "SELECT 1 LIMIT 1 UNION SELECT 2",
                "SELECT 1 ORDER BY 1 UNION ALL SELECT 2",
                "SELECT 1 EXCEPT ALL SELECT 2",
                "SELECT 1 UNION (SELECT 2)",
                "SELECT 1 UNION ALL SELECT * FROM a",
                "SELECT nope FROM a UNION SELECT 1",
                "SELECT 1 UNION SELECT 2 LIMIT 'x'",
                "SELECT 1 UNION SELECT k FROM a ORDER BY 1 LIMIT k",
                "SELECT 1 UNION ALL SELECT 2 HAVING 1",
            }, .same);
        }
    }.run);
}

test "compound: the collation of a column is that of the first SELECT that has one" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "collated.db", combined_tables);
            var opened: Opened = undefined;
            try opened.init(space, "collated.db");
            defer opened.deinit();
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}", .{log.written()});
            // Which one of the values that are the same is given can differ.
            for ([_]struct { []const u8, usize }{
                .{ "SELECT c FROM t UNION SELECT s FROM t", 8 },
                .{ "SELECT 'ABC' UNION SELECT s COLLATE NOCASE FROM t WHERE id=3", 1 },
                .{ "SELECT s FROM t WHERE id=3 UNION SELECT 'ABC' COLLATE NOCASE", 2 },
                .{ "SELECT 'x' UNION SELECT 'X' UNION ALL SELECT 'y' COLLATE nocase", 2 },
                .{ "SELECT 'x' UNION SELECT 'X' UNION SELECT s FROM t WHERE 0 UNION SELECT c FROM t WHERE 0", 2 },
                .{ "SELECT +c FROM t UNION SELECT 'AB'", 3 },
                .{ "SELECT CAST(c AS TEXT) FROM t EXCEPT SELECT 'aB'", 2 },
                .{ "SELECT c || '' FROM t UNION SELECT 'aB'", 7 },
                .{ "SELECT c || '' FROM t UNION SELECT 'aB' COLLATE nocase", 3 },
                .{ "SELECT ('x' COLLATE nocase) || 'y' UNION SELECT 'XY'", 1 },
                .{ "SELECT id FROM a UNION SELECT 'x' COLLATE nocase UNION SELECT 'X'", 5 },
                .{ "SELECT rowid FROM a UNION SELECT 'x' COLLATE nocase UNION SELECT 'X'", 5 },
                .{ "SELECT k FROM a UNION SELECT 'x' COLLATE nocase UNION SELECT 'X'", 5 },
                .{ "SELECT max(c) FROM t UNION SELECT 'B' COLLATE nocase UNION SELECT 'b'", 1 },
                .{ "SELECT id FROM a FULL JOIN b USING (id) UNION SELECT 'P' COLLATE nocase UNION SELECT 'p'", 5 },
                .{ "SELECT x FROM a FULL JOIN b USING (id) UNION SELECT 'P' COLLATE nocase UNION SELECT 'p'", 4 },
                .{ "SELECT 'a ', 'a' COLLATE nocase UNION SELECT 'a' COLLATE rtrim, 'A'", 1 },
                .{ "SELECT 'x' UNION SELECT 'X' ORDER BY 1 COLLATE nocase", 2 },
                .{ "SELECT c FROM t INTERSECT SELECT 'ab' ORDER BY 1 COLLATE binary", 1 },
            }) |case| {
                errdefer std.debug.print("sql: {s}\n", .{case[0]});
                const expected = try statements.run(arena, space, sqlite3, "collated.db", &.{.{ .sql = case[0], .columns = if (std.mem.find(u8, case[0], "'a '") != null) 2 else 1 }}, &log.writer);
                const outcome = try answer(arena, opened.db, case[0]);
                try testing.expectEqual(case[1], outcome.rows.len);
                const rows = try query_tests.withoutLooks(arena, expected[0].rows);
                try query_tests.expectSameAnswer(arena, rows, expected[0].refusal, .{ .rows = try query_tests.withoutLooks(arena, outcome.rows), .refusal = outcome.refusal });
            }
            _ = try compare(arena, space, sqlite3, "collated.db", opened.db, &.{
                "SELECT 1 COLLATE nope UNION ALL SELECT 2",
                "SELECT 1 COLLATE nope UNION ALL SELECT 2 ORDER BY 1",
                "SELECT 1 COLLATE nope UNION ALL SELECT 2 ORDER BY 1 COLLATE nocase",
                "SELECT 1 COLLATE nope UNION SELECT 2 ORDER BY 1 COLLATE nocase",
                "SELECT 1, 1 COLLATE nope UNION ALL SELECT 2, 3 ORDER BY 1",
                "SELECT 1 COLLATE nocase UNION SELECT 2 COLLATE nope UNION SELECT 3",
                "SELECT 1 UNION SELECT 2 COLLATE nope",
                "SELECT 1 UNION ALL SELECT 2 ORDER BY 1, 1 COLLATE nope",
            }, .same);
        }
    }.run);
}

test "compound: beside a COLLATE in the ORDER BY, integers become real numbers where they do in sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions find the type of a column in another way.
            if (is_old) return;
            try create(arena, space, sqlite3, "typed.db", combined_tables);
            var opened: Opened = undefined;
            try opened.init(space, "typed.db");
            defer opened.deinit();
            // No two rows that are the same look different here, so the type of each value counts.
            var sources: std.ArrayList([]const u8) = .empty;
            for ([_][]const u8{
                // The type is that of the first column that has one.
                "r FROM t WHERE 0 UNION SELECT k FROM a",                        "k FROM a UNION SELECT r FROM t WHERE 0",                                       "+k FROM a UNION SELECT r FROM t WHERE 0",
                "NULL UNION SELECT r FROM t WHERE 0 EXCEPT SELECT 8",            "r COLLATE nocase FROM t WHERE 0 UNION SELECT 7",                               "+r FROM t WHERE 0 UNION SELECT 7",
                "max(r) FROM t WHERE 0 UNION SELECT 7",                          "id FROM a UNION SELECT r FROM t WHERE 0",                                      "r FROM t JOIN a USING (id) WHERE 0 UNION SELECT 7",
                "v FROM t WHERE 0 UNION SELECT r FROM t WHERE 0 UNION SELECT 7",
                // A `CAST` has one too, but not in the first `SELECT`.
                "CAST(k AS REAL) FROM a WHERE 0 UNION SELECT 7",                                "7 UNION SELECT CAST(x AS REAL) FROM a WHERE 0",
                "CAST(k AS REAL) COLLATE nocase FROM a WHERE 0 UNION SELECT 7",
                // It does not count beside what can be text.
                 "r FROM t WHERE 0 UNION SELECT 1 UNION SELECT '7'",                             "r FROM t WHERE 0 UNION SELECT 1 UNION SELECT x'37'",
                "r FROM t WHERE 0 UNION SELECT 1 UNION SELECT NULL",             "r FROM t WHERE 0 UNION SELECT 1 UNION SELECT s FROM t WHERE 0",                "r FROM t WHERE 0 UNION SELECT 1 UNION SELECT v FROM t WHERE 0",
                "r FROM t WHERE 0 UNION SELECT 1 UNION SELECT n FROM t WHERE 0", "r FROM t WHERE 0 UNION SELECT abs(1)",                                         "r FROM t WHERE 0 UNION SELECT 1 + 1",
                "r FROM t WHERE 0 UNION SELECT 1 || 1",                          "r FROM t WHERE 0 UNION SELECT count(*) FROM a",                                "r FROM t WHERE 0 UNION SELECT CASE WHEN 1 THEN 1 END",
                "r FROM t WHERE 0 UNION SELECT CASE WHEN 1 THEN 1 ELSE 'x' END", "r FROM t WHERE 0 UNION SELECT CASE 'x' WHEN 1 THEN 1 ELSE 2 END",              "r FROM t WHERE 0 UNION SELECT ?1 UNION SELECT 1",
                "r FROM t WHERE 0 UNION SELECT -'1'",                            "r FROM t WHERE 0 UNION SELECT +'1' UNION SELECT 1",                            "r FROM t WHERE 0 UNION SELECT CAST(1 AS INT)",
                "r FROM t WHERE 0 UNION SELECT CAST(1 AS TEXT) UNION SELECT 1",  "r FROM t WHERE 0 UNION SELECT 1 LIKE 1",                                       "r FROM t WHERE 0 UNION SELECT 1 IN (1)",
                "r FROM t WHERE 0 UNION SELECT 'a' BETWEEN 'a' AND 'b'",         "r FROM t WHERE 0 UNION SELECT true",                                           "r FROM t WHERE 0 UNION SELECT 1 EXCEPT SELECT 's'",
                "r FROM t WHERE 0 UNION SELECT k FROM a FULL JOIN b USING (k)",
                // Two integers can become the same number, but only after the rows were compared.
                 "r FROM t WHERE 0 UNION SELECT 9007199254740993 UNION SELECT 9007199254740992", "r FROM t WHERE 0 UNION ALL SELECT 2 EXCEPT SELECT 1 UNION ALL SELECT 2",
                "r FROM t WHERE 0 UNION ALL SELECT 2 UNION ALL SELECT 1",
            }) |source| for ([_][]const u8{ "", " COLLATE binary", " DESC NULLS FIRST", " COLLATE nocase DESC LIMIT 1" }) |end| {
                try sources.append(arena, try std.fmt.allocPrint(arena, "SELECT {s} ORDER BY 1{s}", .{ source, end }));
            };
            // The `COLLATE` can be anywhere in any term, but not only in the column.
            try sources.appendSlice(arena, &.{
                "SELECT r, 1 FROM t WHERE 0 UNION SELECT k, x FROM a ORDER BY 1, x COLLATE nocase, x",
                "SELECT r, 'a' FROM t WHERE 0 UNION SELECT k, x COLLATE nocase || '' AS w FROM a ORDER BY w, 1",
                "SELECT r, 'a' FROM t WHERE 0 UNION SELECT k, upper(x COLLATE nocase) FROM a ORDER BY upper(x COLLATE nocase), 1",
                "SELECT r, 1 FROM t WHERE 0 UNION SELECT k, CASE WHEN x COLLATE nocase = 'P' THEN 1 END FROM a ORDER BY CASE WHEN x COLLATE nocase = 'P' THEN 1 END, 1",
                "SELECT r, 1 FROM t WHERE 0 UNION SELECT k, x COLLATE nocase IN ('P') FROM a ORDER BY x COLLATE nocase IN ('P'), 1",
                "SELECT r, 1 FROM t WHERE 0 UNION SELECT k, x COLLATE nocase LIKE 'p' FROM a ORDER BY x COLLATE nocase LIKE 'p', 1",
                "SELECT r, 1 FROM t WHERE 0 UNION SELECT k, x BETWEEN 1 AND 'x' COLLATE nocase FROM a ORDER BY x BETWEEN 1 AND 'x' COLLATE nocase, 1",
                "SELECT r, 1 FROM t WHERE 0 UNION SELECT k, CAST(x COLLATE nocase AS TEXT) FROM a ORDER BY CAST(x COLLATE nocase AS TEXT), 1, 2 COLLATE binary",
            });
            try testing.expect(try compare(arena, space, sqlite3, "typed.db", opened.db, sources.items, .same) > sources.items.len);
        }
    }.run);
}

test "compound: a term of ORDER BY is a column of any SELECT, by its number, its name, or as it is written" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "terms.db", combined_tables);
            var opened: Opened = undefined;
            try opened.init(space, "terms.db");
            defer opened.deinit();
            _ = try compare(arena, space, sqlite3, "terms.db", opened.db, &.{
                "SELECT 1, 2 AS a UNION ALL SELECT 3 AS a, 1 ORDER BY a",
                "SELECT 1 AS b, 2 UNION ALL SELECT 3, 1 AS b ORDER BY b DESC",
                "SELECT 2 AS c, 1 AS d UNION ALL SELECT 1 AS d, 2 AS c ORDER BY d",
                "SELECT n FROM t WHERE id < 5 UNION SELECT k FROM a ORDER BY t.n",
                "SELECT n FROM t WHERE id < 5 UNION SELECT k FROM a ORDER BY main.a.k DESC",
                "SELECT n AS z FROM t UNION SELECT k FROM a ORDER BY n",
                "SELECT n AS z, n+1 FROM t UNION SELECT 1, k FROM a ORDER BY z+1, 1",
                "SELECT x FROM a UNION SELECT k + 1 FROM b ORDER BY (k+01) COLLATE binary DESC",
                "SELECT k IS NULL FROM a UNION SELECT k FROM b ORDER BY k ISNULL",
                "SELECT k + 10 FROM a UNION SELECT k + 1_0.5 FROM b ORDER BY k + 0x0A",
                "SELECT k + 10 FROM a UNION SELECT k + 1_0.5 FROM b ORDER BY k + 10.5 DESC",
                "SELECT x LIKE 'p' FROM a UNION SELECT 2 ORDER BY LIKE('p', x)",
                "SELECT k COLLATE nocase FROM a UNION SELECT k FROM b ORDER BY k",
                "SELECT rowid FROM a UNION SELECT y FROM b ORDER BY id DESC",
                "SELECT * FROM a UNION SELECT * FROM b ORDER BY y, 1, 2",
                "SELECT * FROM a UNION SELECT * FROM b ORDER BY b.k, a.id, 3",
                "SELECT a.k, b.k FROM a, b UNION SELECT 1, 2 AS k ORDER BY k, 1",
                "SELECT count(*), count(*) + 1 FROM a UNION ALL SELECT 1, 2 ORDER BY count(*) + 1",
                "SELECT 1 UNION ALL SELECT count(*) FROM t ORDER BY count(*)",
                "SELECT 'x' UNION ALL SELECT 2 ORDER BY 'x'",
                "SELECT 1 AS a UNION ALL SELECT 2 ORDER BY \"a\" DESC",
                "SELECT 1 UNION ALL SELECT 2 ORDER BY +0x1 DESC, 1, 1",
                "SELECT x AS \"true\" FROM a UNION SELECT 1 ORDER BY true",
                "SELECT k FROM a UNION SELECT 3 ORDER BY 1 NULLS LAST",
                "SELECT k, id FROM a UNION SELECT 3, NULL ORDER BY 1 DESC NULLS FIRST, 2 DESC",
                // These are refused.
                "SELECT 1 AS a UNION ALL SELECT 2 ORDER BY a+0",
                "SELECT 1 UNION ALL SELECT 2 ORDER BY 1.0",
                "SELECT 1 UNION ALL SELECT 2 ORDER BY '1'",
                "SELECT 1 UNION ALL SELECT 2 ORDER BY ?1",
                "SELECT 1 UNION ALL SELECT 2 ORDER BY 2",
                "SELECT 1 UNION ALL SELECT 2 ORDER BY 0",
                "SELECT 1 UNION ALL SELECT 2 ORDER BY -1",
                "SELECT 1 UNION ALL SELECT 2 ORDER BY true",
                "SELECT x FROM a UNION ALL SELECT y FROM b ORDER BY rowid",
                "SELECT a.k, b.k FROM a, b UNION ALL SELECT 1, 2 ORDER BY k",
                "SELECT count(*) AS c FROM a UNION ALL SELECT 1 ORDER BY c + 1",
                "SELECT 1 UNION ALL SELECT 1 ORDER BY nope(1)",
            }, .same);
        }
    }.run);
}

test "compound: a statement is refused only for what sqlite3 computes" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions combine the rows in another way.
            if (is_old) return;
            try create(arena, space, sqlite3, "lazy.db", combined_tables);
            var opened: Opened = undefined;
            try opened.init(space, "lazy.db");
            defer opened.deinit();
            const sources = [_][]const u8{
                "SELECT 1 UNION ALL SELECT {bad} LIMIT 1",
                "SELECT 1 UNION ALL SELECT {bad} UNION ALL SELECT 3 LIMIT 1 OFFSET 2",
                "SELECT 1 UNION ALL SELECT {bad} LIMIT 1 OFFSET 1",
                "SELECT {bad} UNION SELECT 2 LIMIT 0",
                "SELECT 1 EXCEPT SELECT {bad}",
                "SELECT 1 WHERE 0 EXCEPT SELECT {bad}",
                "SELECT 1 WHERE 0 INTERSECT SELECT {bad} UNION SELECT 1 ORDER BY 1",
                "SELECT 1 EXCEPT SELECT 1 INTERSECT SELECT {bad} UNION ALL SELECT 4",
                "SELECT {bad} INTERSECT SELECT 1 WHERE 0",
                "SELECT 1 UNION SELECT {bad} LIMIT 2",
                "SELECT 1 UNION ALL SELECT {bad} ORDER BY 1 LIMIT 1",
                "SELECT k FROM a UNION SELECT 1 UNION ALL SELECT {bad} LIMIT 3",
                // The number 1 after the `LIMIT` makes a `UNION` the same as a `UNION ALL`, but not after every other operator.
                "SELECT 2 UNION SELECT {bad} LIMIT 1",
                "SELECT 2 UNION SELECT {bad} LIMIT - -01",
                "SELECT 2 UNION SELECT {bad} LIMIT 0x1",
                "SELECT 2 UNION SELECT {bad} LIMIT 1 OFFSET 0",
                "SELECT 2 UNION SELECT {bad} LIMIT '1'",
                "SELECT 2 UNION SELECT {bad} LIMIT 0 + 1",
                "SELECT 2 UNION SELECT {bad} ORDER BY 1 LIMIT 1",
                "SELECT 2 UNION ALL SELECT 3 UNION SELECT {bad} LIMIT 1",
                "SELECT 2 UNION SELECT 3 UNION SELECT {bad} LIMIT 1",
                "SELECT 2 UNION SELECT 3 UNION ALL SELECT {bad} LIMIT 1",
                "SELECT 2 UNION SELECT 3 UNION ALL SELECT 4 UNION SELECT {bad} LIMIT 1",
                "SELECT 2 EXCEPT SELECT 3 UNION SELECT {bad} LIMIT 1",
                // The second row of `a` is the first one that is not refused.
                "SELECT x, {bad1} FROM a WHERE id > 1 UNION ALL SELECT '0', 0 ORDER BY 1 DESC LIMIT 1",
                "SELECT x, {bad1} FROM a WHERE id > 1 UNION ALL SELECT '0', 0 ORDER BY 1 DESC LIMIT 1 OFFSET 2",
                "SELECT 'z', 1 UNION ALL SELECT x, {bad1} FROM a WHERE id > 1 ORDER BY 1 DESC LIMIT 1",
                "SELECT 'z', 1 UNION ALL SELECT x, {bad1} FROM a WHERE id > 1 ORDER BY 1 DESC",
                "SELECT '0', 0 UNION SELECT 'z', 1 UNION ALL SELECT x, {bad1} FROM a WHERE id > 1 ORDER BY 1 DESC LIMIT 1",
                "SELECT x, {bad1} FROM a WHERE id > 1 UNION SELECT '0', 0 ORDER BY 1 DESC LIMIT 1",
                "SELECT {bad1} FROM a UNION ALL SELECT 9 LIMIT 1 OFFSET 4",
                "SELECT {bad1} FROM a UNION ALL SELECT 9 LIMIT 1 OFFSET 3",
                "SELECT DISTINCT {bad1} FROM a UNION ALL SELECT 9 LIMIT 1 OFFSET 4",
            };
            const texts = try arena.dupe([]const u8, &sources);
            var refused: usize = 0;
            for (texts) |*sql| {
                sql.* = try std.mem.replaceOwned(u8, arena, sql.*, "{bad}", "abs(-9223372036854775808)");
                sql.* = try std.mem.replaceOwned(u8, arena, sql.*, "{bad1}", "abs(-9223372036854775807 - k)");
                refused += @intFromBool((try answer(arena, opened.db, sql.*)).refusal != null);
            }
            _ = try compare(arena, space, sqlite3, "lazy.db", opened.db, texts, .same);
            try testing.expect(refused > texts.len / 4 and refused < texts.len * 3 / 4);
        }
    }.run);
}

test "compound: 500 SELECTs are combined, and 501 are refused" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "many.db", combined_tables);
            var opened: Opened = undefined;
            try opened.init(space, "many.db");
            defer opened.deinit();
            for ([_][]const u8{ "UNION ALL", "UNION", "INTERSECT", "EXCEPT" }) |operator| for ([_][]const u8{ "", " ORDER BY 1 DESC LIMIT 5" }) |end| {
                var sql: Io.Writer.Allocating = .init(arena);
                try sql.writer.writeAll("SELECT id FROM t");
                for (1..500) |i| try sql.writer.print(" {s} SELECT id + {d} FROM a", .{ operator, if (std.mem.eql(u8, operator, "INTERSECT")) 0 else i + 3 });
                const most = try std.mem.concat(arena, u8, &.{ sql.written(), end });
                const outcome = try answer(arena, opened.db, most);
                try testing.expectEqual(null, outcome.refusal);
                try testing.expect(outcome.rows.len > 2);
                const more = try std.mem.concat(arena, u8, &.{ sql.written(), " UNION ALL SELECT 1", end });
                try testing.expectError(error.TooManySelects, opened.db.query(more));
                _ = try compare(arena, space, sqlite3, "many.db", opened.db, &.{ most, more }, .any);
            };
        }
    }.run);
}

/// The index of `g` leaves out most rows, so that they add nothing to what a statement can hold.
const large_tables =
    \\PRAGMA page_size = 512;
    \\CREATE TABLE g(id INTEGER PRIMARY KEY, k INT, s TEXT);
    \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 2000) INSERT INTO g SELECT i, i % 100, printf('%08d', i * 7 % 2000) FROM n;
    \\CREATE INDEX gk ON g(k);
    \\CREATE TABLE h(s TEXT COLLATE nocase PRIMARY KEY, n INT) WITHOUT ROWID;
    \\INSERT INTO h SELECT printf('%08d', id), id % 9 FROM g;
    \\
;

test "compound: with less room, a statement has the same answer or is refused" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "room.db", large_tables);
            var opened: Opened = undefined;
            try opened.init(space, "room.db");
            defer opened.deinit();
            const sources = [_][]const u8{
                "SELECT s FROM g UNION SELECT s FROM h ORDER BY 1",
                "SELECT s, k FROM g EXCEPT SELECT s, n FROM h WHERE n > 2 ORDER BY 2, 1 LIMIT 40 OFFSET 3",
                "SELECT s FROM g INTERSECT SELECT s FROM h WHERE n = 1 INTERSECT SELECT s FROM h WHERE s > '000005'",
                "SELECT {long} || s FROM g WHERE k > 98 UNION SELECT {long} || s FROM g WHERE k < 1 UNION ALL SELECT s FROM h WHERE n = 3",
                "SELECT {long} || s FROM g WHERE k = 3 UNION ALL SELECT {long} || s FROM g WHERE k = 4 ORDER BY 1 LIMIT 15 OFFSET 2",
                "SELECT {long} || id FROM g WHERE k = 3 UNION ALL SELECT DISTINCT {long} || s FROM g WHERE k = 4 UNION ALL SELECT s FROM h LIMIT 45 OFFSET 15",
                "SELECT count(*) FROM g UNION ALL SELECT max(s) FROM h UNION SELECT group_concat(s) FROM g NOT INDEXED WHERE k < 50",
                "SELECT {long} UNION SELECT {long} || 1 UNION SELECT {long} || 2 EXCEPT SELECT {long} || 1",
            };
            var refused: usize = 0;
            var answered: usize = 0;
            // How often a `SELECT` had to read its rows once more without an index, after it or another one had given some.
            var retried: usize = 0;
            for (sources) |form| {
                const sql = try std.mem.replaceOwned(u8, arena, form, "{long}", "'" ++ @as([3000]u8, @splat('y')) ++ "'");
                errdefer std.debug.print("sql: {s}\n", .{form});
                const expected = try answer(arena, opened.db, sql);
                try testing.expectEqual(null, expected.refusal);
                try testing.expect(expected.rows.len > 1);
                const pages = try query_tests.countPagesOf(&opened, sql, .{});
                for ([_]usize{ 1, 600, 4096, 9000, 16 * 1024, 32 * 1024, 64 * 1024, 100 * 1024, 200 * 1024, 1 << 20 }) |max_held| {
                    errdefer std.debug.print("max_held: {d}\n", .{max_held});
                    var steady = query_tests.steadyAllocator();
                    const db: *azito.Database = try .open(steady.allocator(), opened.file, .{ .max_held = max_held });
                    defer db.close();
                    const statement = try db.prepare(sql);
                    defer statement.deinit();
                    // What the first time leaves behind does not change the second one.
                    var first: ?query_tests.Outcome = null;
                    for (0..2) |_| {
                        const outcome = try collect(arena, try statement.query());
                        if (first) |before| try testing.expectEqualDeep(before, outcome);
                        first = outcome;
                        if (outcome.refusal) |err| {
                            try testing.expectEqual(error.TooBig, err);
                            // Those that were given before are right.
                            try testing.expectEqualDeep(expected.rows[0..outcome.rows.len], outcome.rows);
                            refused += 1;
                        } else {
                            try testing.expectEqualDeep(expected.rows, outcome.rows);
                            answered += 1;
                        }
                    }
                    if (first.?.refusal == null) retried += @intFromBool(try query_tests.countPagesOf(&opened, sql, .{ .max_held = max_held }) > pages);
                }
                _ = try compare(arena, space, sqlite3, "room.db", opened.db, &.{sql}, .any);
            }
            errdefer std.debug.print("refused {d}, answered {d}, retried {d}\n", .{ refused, answered, retried });
            try testing.expect(refused > 20 and answered > 40 and retried > 2);
        }
    }.run);
}

test "compound: an index is never the reason to refuse a statement" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "index.db", large_tables ++
                \\CREATE INDEX gks ON g(k, s);
                \\CREATE TABLE e(id INTEGER PRIMARY KEY, j INT);
                \\INSERT INTO e SELECT id, id FROM g WHERE id % 20 = 3;
                \\
            );
            var opened: Opened = undefined;
            try opened.init(space, "index.db");
            defer opened.deinit();
            // How many statements had to start again without the index, and have an answer.
            var retried: usize = 0;
            for ([_][]const u8{
                "SELECT {long} || s FROM g WHERE k > 98 UNION SELECT {long} || s FROM g WHERE k < 1 ORDER BY 1",
                "SELECT {long} || s, id FROM g WHERE k = 3 UNION ALL SELECT {long} || s, 1 FROM g WHERE k = 4 ORDER BY 2, 1",
                "SELECT s FROM g WHERE k = 3 UNION SELECT {long} || s FROM g WHERE k = 4 UNION ALL SELECT 1",
                "SELECT {long} || s FROM g WHERE k = 3 EXCEPT SELECT {long} || s FROM g WHERE k < 2",
                "SELECT s FROM g WHERE k = 3 INTERSECT SELECT s FROM g WHERE k = 3 UNION ALL SELECT {long} || id FROM g WHERE k = 5 LIMIT 30 OFFSET 2",
                // The `LIMIT` is small enough to read the rows in the order of the index.
                "SELECT k, s, {long} || s FROM g UNION ALL SELECT k, s, {long} || s FROM g ORDER BY 1 DESC, 2 DESC LIMIT 15",
                // `e` is read first.
                "SELECT {long} || g.s FROM g JOIN e ON g.k = e.j UNION SELECT 1 ORDER BY 1",
            }) |form| {
                const sql = try std.mem.replaceOwned(u8, arena, form, "{long}", "'" ++ @as([3000]u8, @splat('y')) ++ "'");
                errdefer std.debug.print("sql: {s}\n", .{form});
                const without = try std.mem.replaceOwned(u8, arena, try std.mem.replaceOwned(u8, arena, sql, " FROM g", " FROM g NOT INDEXED"), " JOIN e ", " CROSS JOIN e ");
                _ = try compare(arena, space, sqlite3, "index.db", opened.db, &.{sql}, .any);
                const pages = try query_tests.countPagesOf(&opened, sql, .{});
                for ([_]usize{ 1024, 8 * 1024, 20 * 1024, 30 * 1024, 48 * 1024, 64 * 1024, 90 * 1024, 128 * 1024, 1 << 20 }) |max_held| {
                    errdefer std.debug.print("max_held: {d}\n", .{max_held});
                    var steady = query_tests.steadyAllocator();
                    const db: *azito.Database = try .open(steady.allocator(), opened.file, .{ .max_held = max_held });
                    defer db.close();
                    const expected = try answer(arena, db, without);
                    const outcome = try answer(arena, db, sql);
                    try testing.expectEqual(expected.refusal, outcome.refusal);
                    try testing.expectEqualDeep(try query_tests.sorted(arena, expected.rows), try query_tests.sorted(arena, outcome.rows));
                    if (outcome.refusal == null) retried += @intFromBool(try query_tests.countPagesOf(&opened, sql, .{ .max_held = max_held }) > pages);
                }
            }
            errdefer std.debug.print("retried: {d}\n", .{retried});
            try testing.expect(retried > 5);
        }
    }.run);
}

test "compound: a prepared statement follows what sqlite3 changed since the last time" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "live.db", combined_tables ++ "CREATE TABLE e(y TEXT, k INT);\nINSERT INTO e SELECT y, k FROM b;\n");
            var opened: Opened = undefined;
            try opened.init(space, "live.db");
            defer opened.deinit();
            const sql = "SELECT x, k FROM a UNION SELECT * FROM e WHERE k = 1 UNION ALL SELECT e.y, a.id FROM e JOIN a USING (k) ORDER BY y, 2";
            const statement = try opened.db.prepare(sql);
            defer statement.deinit();
            for ([_]struct { []const u8, ?anyerror }{
                .{ "SELECT 1", null },
                // The collation of a column, and then an index, are other ones.
                .{ "DROP TABLE a; CREATE TABLE a(id INTEGER PRIMARY KEY, k INT, x TEXT COLLATE nocase); INSERT INTO a VALUES (1, 1, 'p'), (2, 1, 'P'), (3, 3, 'q')", null },
                .{ "CREATE INDEX ak ON a(k)", null },
                .{ "ALTER TABLE e ADD COLUMN more", error.ColumnCountMismatch },
                .{ "ALTER TABLE e DROP COLUMN more; DELETE FROM a", null },
            }) |case| {
                errdefer std.debug.print("{s}\n", .{case[0]});
                const result = try sqlite3.run(space, "live.db", &.{case[0]}, .{});
                defer result.deinit(space.gpa);
                try testing.expect(result.term.success());
                if (case[1]) |err| {
                    for (0..2) |_| try testing.expectError(err, statement.query());
                } else for (0..2) |_| try testing.expectEqualDeep(try answer(arena, opened.db, sql), try collect(arena, try statement.query()));
                var log: Io.Writer.Allocating = .init(arena);
                const expected = try statements.run(arena, space, sqlite3, "live.db", &.{.{ .sql = sql, .columns = 2 }}, &log.writer);
                const outcome = try answer(arena, opened.db, sql);
                try query_tests.expectSameAnswer(arena, try query_tests.withoutLooks(arena, expected[0].rows), expected[0].refusal, .{ .rows = try query_tests.withoutLooks(arena, outcome.rows), .refusal = outcome.refusal });
            }
        }
    }.run);
}

test "compound: the combined statements of every seed have the answers of sqlite3" {
    try forEach(struct {
        fn run(_: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions are lazy in other places, and read some numbers in another way.
            if (is_old) return;
            var seen: query_tests.SeenAnswers = .{};
            for (0..seeds.count) |seed| {
                var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                var log: Io.Writer.Allocating = .init(arena);
                errdefer std.debug.print("{s}", .{log.written()});
                try query_tests.compareScript(arena, space, sqlite3, seed, try query_gen.generateCompounds(arena, seed), &seen, &log.writer);
            }
            errdefer std.debug.print("{any}\n", .{seen});
            try testing.expectEqual(query_gen.compound_count * seeds.count, seen.with_rows + seen.without_rows + seen.refused_at_start + seen.refused_later);
            // The comparison means little if some kinds of results never come up.
            try testing.expect(seen.with_rows > 30 * seeds.count);
            try testing.expect(seen.combined_shorter > 5 * seeds.count);
            try testing.expect(seen.refused_at_start > 3 * seeds.count);
            try testing.expect(seen.refused_later > seeds.count);
            try testing.expect(seen.limited_with_rows > 5 * seeds.count);
            try testing.expect(seen.ordered_with_rows > 8 * seeds.count);
            try testing.expect(seen.ordered_and_limited > 2 * seeds.count);
            try testing.expectEqual(0, seen.with_open_row);
        }
    }.run);
}
