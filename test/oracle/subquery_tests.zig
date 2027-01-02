//! Compares statements with a `SELECT` in a `FROM` with the real sqlite3.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;
const azito = @import("azito");
const combined_tables = @import("compound_tests.zig").combined_tables;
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

/// Compares the answers to `sources` on `combined_tables`, whatever the order of the rows is.
fn compareAll(comptime sources: []const []const u8) !void {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions compute conditions and columns in other places, and give some columns another affinity.
            if (is_old) return;
            try create(arena, space, sqlite3, "inner.db", combined_tables);
            var opened: Opened = undefined;
            try opened.init(space, "inner.db");
            defer opened.deinit();
            _ = try compare(arena, space, sqlite3, "inner.db", opened.db, sources, .any);
        }
    }.run);
}

/// Is refused when it is computed.
const failing = "abs(-9223372036854775808)";
/// The same for the rows of a table, so that it is not a constant.
const failing_row = "abs(-9223372036854775808 + 0 * id)";

test "subquery: the columns have the names that they have in sqlite3" {
    try compareAll(&.{
        "SELECT a FROM (SELECT 2 AS a, 3 AS a)",
        "SELECT \"a:1\" FROM (SELECT 2 AS a, 3 AS a)",
        "SELECT \"a:2\", \"a:3\" FROM (SELECT 2 AS a, 3 AS A, 4 AS \"a:1\", 5 AS a)",
        "SELECT \"a:5\", \"a:1\", a FROM (SELECT 1 AS \"a:5\", 2 AS \"a:5\", 3 AS a)",
        "SELECT \"1+1\" FROM (SELECT 1+1)",
        "SELECT \"1  + 1 /* x */\" FROM (SELECT 1  + 1 /* x */ )",
        "SELECT \"count( * )\", \"'x'\" FROM (SELECT count( * ), 'x' FROM t)",
        "SELECT n, \"n:1\", \"+n\" FROM (SELECT t.n, (n) COLLATE nocase, +n FROM t)",
        // These words get another name.
        "SELECT column1, column2 FROM (SELECT 5 AS \"true\", false)",
        // The columns of a `*`, and a name that is only the one of the rowid.
        "SELECT id, \"id:1\", x, y FROM (SELECT * FROM a JOIN b USING (k))",
        "SELECT rowid FROM (SELECT rowid FROM a)",
        "SELECT x FROM (SELECT 1 AS x UNION SELECT 2 AS y)",
        "SELECT z.a, z.* FROM (SELECT 1 AS a) AS z",
        "SELECT z.a FROM ((SELECT 1 AS a) z)",
        "SELECT * FROM (SELECT 1 AS x), (SELECT 2 AS x)",
        "SELECT * FROM ((SELECT 1 AS a) JOIN (SELECT 2 AS b))",
        "SELECT * FROM (SELECT * FROM (SELECT * FROM a), b) WHERE \"id:1\" = id",
        // These are refused.
        "SELECT id FROM (SELECT rowid FROM a)",
        "SELECT oid FROM (SELECT rowid FROM a)",
        "SELECT rowid FROM (SELECT * FROM a)",
        "SELECT a.x FROM (SELECT x FROM a)",
        "SELECT main.z.k FROM (SELECT k FROM b) z",
        "SELECT x FROM (SELECT 1 AS x), (SELECT 2 AS x)",
        "SELECT * FROM (SELECT 1 AS x) z JOIN (SELECT 2 AS x) z",
        "SELECT c.x FROM a, ((SELECT 1 AS x) AS c)",
        "SELECT y FROM (SELECT 1 AS x UNION SELECT 2 AS y)",
        "SELECT * FROM a, (SELECT a.k)",
        "SELECT * FROM a, (SELECT k)",
        "SELECT * FROM a x, (SELECT * FROM x)",
        "SELECT z.* FROM (SELECT 1)",
    });
}

test "subquery: mistakes inside are found, also if nobody needs the value" {
    try compareAll(&.{
        "SELECT 1 FROM (SELECT nope)",
        "SELECT o FROM (SELECT nope(1) AS e, 1 AS o FROM a)",
        "SELECT o FROM (SELECT abs() AS e, 1 AS o FROM a)",
        "SELECT 1 FROM (SELECT 1 ORDER BY 2)",
        "SELECT x FROM (SELECT x FROM a ORDER BY nope) ORDER BY x",
        "SELECT x FROM (SELECT DISTINCT x FROM a ORDER BY nope(1)) ORDER BY x",
        "SELECT x FROM (SELECT x FROM a GROUP BY x ORDER BY max(nope(k))) ORDER BY x",
        "SELECT x FROM (SELECT x FROM a ORDER BY max(k)) ORDER BY x",
        "SELECT 1 FROM (SELECT 1 UNION SELECT 2, 3)",
        "SELECT 1 FROM (SELECT 1 UNION SELECT 2 ORDER BY 1 + 1)",
        "SELECT 1 FROM (SELECT 1 LIMIT 'x')",
        "SELECT 1 FROM (SELECT max(max(k)) FROM a)",
        "SELECT 1 FROM (SELECT 1 HAVING 1)",
        "SELECT 1 FROM (SELECT 'a' COLLATE nope AS x)",
        "SELECT 1 FROM (SELECT ('a' COLLATE nope) || '' AS x FROM a)",
        "SELECT o FROM (SELECT 'a' = 'b' COLLATE nope AS e, 1 AS o)",
        // Nobody looks for these.
        "SELECT x FROM (SELECT x FROM a ORDER BY x COLLATE nope) ORDER BY x",
        "SELECT x FROM (SELECT x FROM a GROUP BY x ORDER BY max(k)) ORDER BY x",
        "SELECT 1 FROM (SELECT 'a' AS x UNION ALL SELECT 'a' COLLATE nope)",
        "SELECT o FROM (SELECT 0x10000000000000000 AS e, 1 AS o FROM a)",
        "SELECT o FROM (SELECT 0x10000000000000000 AS e, 1 AS o)",
    });
}

test "subquery: a column has the affinity and the collation of what it is made from" {
    try compareAll(&.{
        "SELECT x = '5', x = 5 FROM (SELECT s AS x FROM t WHERE id = 1)",
        "SELECT x = '5', x = 5 FROM (SELECT +s AS x FROM t WHERE id = 1)",
        "SELECT x = '5', x = 5 FROM (SELECT +s AS x FROM t WHERE id = 1 LIMIT 1)",
        "SELECT x = '5', x = 5 FROM (SELECT v AS x FROM t WHERE id = 1)",
        "SELECT x = '5', x = 5 FROM (SELECT CAST(v AS TEXT) AS x FROM t)",
        "SELECT x = '2' FROM (SELECT rowid AS x FROM a)",
        // No affinity is not the same as that of a column without a type.
        "SELECT s = x FROM t, (SELECT 5 AS x) WHERE id = 1",
        "SELECT s = x FROM t, (SELECT v AS x FROM t WHERE id = 1) WHERE id = 1",
        "SELECT x FROM (SELECT c AS x FROM t) WHERE x = 'AB'",
        "SELECT x FROM (SELECT c || '' AS x FROM t) WHERE x = 'AB'",
        "SELECT x FROM (SELECT x COLLATE nocase AS x FROM a) WHERE x = 'p'",
        "SELECT x || '' = 'p' FROM (SELECT x COLLATE nocase AS x FROM a)",
        "SELECT y = x FROM b, (SELECT x COLLATE nocase AS x FROM a), (SELECT 1)",
        "SELECT max(x), count(DISTINCT x) FROM (SELECT x COLLATE nocase AS x FROM a)",
        // Of combined `SELECT`s, all affinities count, but only the first collation.
        "SELECT x = '5' FROM (SELECT n AS x FROM t WHERE id = 1 UNION ALL SELECT s FROM t WHERE id = 1)",
        "SELECT x = '5' FROM (SELECT s AS x FROM t WHERE id = 1 UNION ALL SELECT n FROM t WHERE id = 1)",
        "SELECT x = '5' FROM (SELECT n AS x FROM t WHERE id = 1 UNION ALL SELECT k + 4 FROM a WHERE id = 1)",
        "SELECT x = 5 FROM (SELECT v AS x FROM t WHERE id = 1 UNION ALL SELECT s FROM t WHERE id = 1)",
        "SELECT x = 5, x = '5' FROM (SELECT 5 AS x UNION ALL SELECT s FROM t WHERE id = 1)",
        "SELECT x = 5, x = '5' FROM (SELECT '5' AS x UNION ALL SELECT s FROM t WHERE id = 1)",
        "SELECT x = 'ab' FROM (SELECT 'AB' AS x UNION ALL SELECT 'ab' COLLATE nocase)",
        "SELECT x = 'ab' FROM (SELECT 'AB' COLLATE nocase AS x UNION ALL SELECT 'AB')",
        // The integers of a `REAL` column become real numbers.
        "SELECT typeof(x), x FROM (SELECT r AS x FROM t WHERE id = 5 UNION ALL SELECT k FROM a WHERE id = 1)",
        "SELECT x, typeof(x) FROM (SELECT k AS x FROM a WHERE id = 1 UNION ALL SELECT r FROM t WHERE id = 1)",
        "SELECT x, typeof(x) FROM (SELECT x FROM (SELECT r AS x FROM t WHERE id = 1 UNION ALL SELECT 7) LIMIT 9)",
        "SELECT x, typeof(x) FROM (SELECT CAST(1 AS REAL) AS x UNION ALL SELECT 2)",
        "SELECT x, typeof(x) FROM (SELECT r AS x FROM t WHERE id = 1 UNION ALL SELECT x FROM a WHERE id = 1 UNION ALL SELECT 2)",
    });
}

test "subquery: a condition on combined SELECTs compares in each of them, as sqlite3 does" {
    try compareAll(&.{
        "SELECT x FROM (SELECT 1 AS x UNION ALL SELECT n FROM t) WHERE x = '1'",
        "SELECT x FROM (SELECT n AS x FROM t WHERE id = 1 UNION ALL SELECT k + 4 FROM a WHERE id = 1) WHERE x = '5'",
        "SELECT x FROM (SELECT n AS x FROM t WHERE id = 1 UNION ALL SELECT k + 4 FROM a WHERE id = 1 LIMIT 9) WHERE x = '5'",
        "SELECT x FROM (SELECT n AS x FROM t WHERE id = 1 UNION ALL SELECT 5) WHERE x BETWEEN '4' AND '6'",
        "SELECT x FROM (SELECT n AS x FROM t WHERE id = 1 UNION ALL SELECT 5) WHERE x IN ('5', 9) OR x IS NULL",
        "SELECT count(x) FROM (SELECT 5 AS x UNION ALL SELECT n FROM t) WHERE CASE WHEN x = '5' THEN 1 END",
        "SELECT x FROM (SELECT 1 AS x UNION SELECT n FROM t) WHERE x = '1'",
        "SELECT x FROM (SELECT DISTINCT 1 AS x UNION ALL SELECT n FROM t) WHERE x = '1'",
        "SELECT x, typeof(x) FROM (SELECT r AS x FROM t WHERE id = 5 UNION ALL SELECT k FROM a WHERE id = 1) WHERE typeof(x) = 'real'",
        "SELECT x FROM (SELECT x FROM a UNION ALL SELECT c FROM t) WHERE x = 'AB'",
        "SELECT x FROM (SELECT c AS x FROM t UNION ALL SELECT x FROM a) WHERE x = 'P'",
        "SELECT 1 FROM (SELECT n AS x FROM t WHERE id = 1 UNION ALL SELECT k + 4 FROM a WHERE id = 1) GROUP BY x HAVING x = '5'",
        // A condition of a join counts too, but only for its own side.
        "SELECT a.id, x FROM a JOIN (SELECT 5 AS x UNION ALL SELECT n FROM t) ON x = '5'",
        "SELECT a.id, x FROM a LEFT JOIN (SELECT 5 AS x UNION ALL SELECT n FROM t) ON x = '5' AND a.id = 1",
        "SELECT a.id, x FROM a LEFT JOIN (SELECT 5 AS x UNION ALL SELECT n FROM t) ON a.id = 1 WHERE x = '5'",
        "SELECT a.id, x FROM a RIGHT JOIN (SELECT 5 AS x UNION ALL SELECT n FROM t) ON x = '5' AND a.id = 1",
        "SELECT a.id, x FROM (SELECT 5 AS x UNION ALL SELECT n FROM t) RIGHT JOIN a ON a.id = 1 AND x = '5' WHERE a.k = 1",
        // On the left side of a `RIGHT` or `FULL JOIN`, sqlite3 does not do this for a `SELECT` in a `SELECT`, unless it is joined with something there.
        "SELECT count(x) FROM (SELECT x FROM (SELECT 5 AS x UNION ALL SELECT n FROM t) WHERE x = '5') FULL JOIN a ON 1",
        "SELECT count(x) FROM (SELECT x FROM (SELECT x FROM (SELECT 5 AS x UNION ALL SELECT n FROM t) WHERE x = '5')) RIGHT JOIN a ON 1",
        "SELECT count(x) FROM (SELECT x FROM (SELECT 5 AS x UNION ALL SELECT n FROM t), b WHERE x = '5') FULL JOIN a ON 1",
        "SELECT count(x) FROM a FULL JOIN (SELECT x FROM (SELECT 5 AS x UNION ALL SELECT n FROM t) WHERE x = '5') ON 1",
        "SELECT count(x) FROM (SELECT x FROM (SELECT 5 AS x UNION ALL SELECT n FROM t) WHERE x = '5') FULL JOIN a ON 1 WHERE x IS NOT NULL",
        // Two levels.
        "SELECT x FROM (SELECT x FROM (SELECT 5 AS x UNION ALL SELECT n FROM t) UNION ALL SELECT '5') WHERE x = '5'",
    });
}

test "subquery: a column is computed only where sqlite3 computes it" {
    const failing_of_o = "abs(-9223372036854775808 + 0 * o)";
    const from_row = failing_row ++ " AS e, id AS o FROM b";
    try compareAll(&.{
        "SELECT o FROM (SELECT " ++ failing ++ " AS e, 1 AS o)",
        "SELECT * FROM (SELECT " ++ failing ++ " AS e, 1 AS o) WHERE o = 2",
        "SELECT count(*) FROM (SELECT " ++ from_row ++ ")",
        "SELECT o FROM (SELECT " ++ from_row ++ " LIMIT 9)",
        "SELECT o FROM (SELECT e, o FROM (SELECT " ++ from_row ++ " LIMIT 5) LIMIT 5)",
        "SELECT o FROM (SELECT " ++ from_row ++ " UNION ALL SELECT 1, 2)",
        "SELECT CASE WHEN o THEN 1 ELSE e END FROM (SELECT " ++ from_row ++ ")",
        "SELECT CASE WHEN o THEN 1 ELSE e END FROM (SELECT " ++ from_row ++ " LIMIT 9)",
        "SELECT e FROM (SELECT " ++ from_row ++ ") WHERE o > 9",
        "SELECT * FROM (SELECT " ++ from_row ++ " UNION ALL SELECT 9, 9) WHERE o = 9",
        "SELECT * FROM (SELECT DISTINCT " ++ from_row ++ ") WHERE o = 9",
        "SELECT * FROM (SELECT " ++ from_row ++ " UNION SELECT 9, 9) WHERE o = 9",
        "SELECT * FROM (SELECT o, max(e) FROM (SELECT " ++ from_row ++ ") GROUP BY o) WHERE o = 9",
        "SELECT * FROM (SELECT " ++ from_row ++ " ORDER BY id) WHERE o = 9",
        "SELECT o FROM (SELECT o FROM (SELECT " ++ from_row ++ ") ORDER BY e) ORDER BY o",
        "SELECT a.id, e FROM a LEFT JOIN (SELECT " ++ from_row ++ ") z ON a.id = z.o AND z.o = 9",
        "SELECT e FROM a CROSS JOIN (SELECT DISTINCT " ++ from_row ++ ") WHERE a.x = 'zz'",
        // An order from further inside is about other columns than the ones in the same places outside.
        "SELECT o FROM (SELECT " ++ failing_of_o ++ " AS e, o FROM (SELECT id AS o FROM b ORDER BY o) LIMIT 9) WHERE o > 0",
        "SELECT o FROM (SELECT " ++ failing_of_o ++ " AS e, o FROM (SELECT o FROM (SELECT id AS o FROM b ORDER BY o)) LIMIT 9) WHERE o > 0",
        "SELECT o FROM (SELECT " ++ failing_of_o ++ " AS e, o FROM (SELECT id AS o FROM b ORDER BY 1) LIMIT 9) WHERE o > 0",
        "SELECT o FROM (SELECT o, " ++ failing_of_o ++ " AS e FROM (SELECT k, id AS o FROM b ORDER BY k DESC, 2) LIMIT 9) WHERE o > 0",
        "SELECT o FROM (SELECT " ++ failing_of_o ++ " AS e, o FROM (SELECT id AS o FROM b ORDER BY o LIMIT 3))",
        // An order further inside than a `LIMIT` is ignored if there is another one outside.
        "SELECT o FROM (SELECT o FROM (SELECT " ++ from_row ++ " ORDER BY e) LIMIT 99) ORDER BY o",
        "SELECT o FROM (SELECT o FROM (SELECT o FROM (SELECT " ++ from_row ++ " ORDER BY e) LIMIT 99)) ORDER BY 1 + 1",
        "SELECT o FROM (SELECT o FROM (SELECT " ++ from_row ++ " ORDER BY e) WHERE o > 1 LIMIT 99) ORDER BY o DESC",
        "SELECT o FROM (SELECT o, " ++ failing_of_o ++ " AS e FROM (SELECT id AS o FROM b LIMIT 99) ORDER BY e) ORDER BY o",
        "SELECT count(*) FROM (SELECT o, " ++ failing_of_o ++ " AS e FROM (SELECT id AS o FROM b LIMIT 99) ORDER BY e), a",
        // But not if it is written beside the `LIMIT`, because it tells which rows these are.
        "SELECT o FROM (SELECT o FROM (SELECT id AS o FROM b ORDER BY id DESC LIMIT 2)) ORDER BY o",
        "SELECT o FROM (SELECT id AS o FROM b ORDER BY id DESC LIMIT 2) ORDER BY o",
        "SELECT o FROM (SELECT o FROM (SELECT o FROM (SELECT id AS o FROM b ORDER BY id DESC LIMIT 2)) ORDER BY o) ORDER BY o DESC",
        // These are refused.
        "SELECT o FROM (SELECT " ++ from_row ++ " ORDER BY e LIMIT 99) ORDER BY o",
        "SELECT o FROM (SELECT o FROM (SELECT " ++ from_row ++ " ORDER BY e) LIMIT 99)",
        "SELECT o FROM (SELECT o FROM (SELECT " ++ from_row ++ " ORDER BY e) LIMIT 99) ORDER BY o LIMIT 9",
        "SELECT o FROM (SELECT " ++ failing_of_o ++ " AS e, o FROM (SELECT id AS o FROM b ORDER BY o) ORDER BY e LIMIT 9) WHERE o > 0",
        "SELECT o FROM (SELECT " ++ failing_of_o ++ " AS e, o FROM (SELECT id AS o FROM b ORDER BY o) ORDER BY 1 LIMIT 9) WHERE o > 0",
        "SELECT e FROM (SELECT " ++ from_row ++ ")",
        "SELECT o FROM (SELECT DISTINCT " ++ from_row ++ ")",
        "SELECT o FROM (SELECT " ++ from_row ++ " UNION SELECT 1, 2)",
        "SELECT o FROM (SELECT DISTINCT " ++ from_row ++ " UNION ALL SELECT 1, 2)",
        "SELECT o FROM (SELECT " ++ failing ++ " AS e, count(*) AS o FROM t)",
        "SELECT o FROM (SELECT " ++ from_row ++ " ORDER BY e)",
        "SELECT o FROM (SELECT " ++ failing ++ " AS e, 1 AS o ORDER BY e)",
        "SELECT * FROM (SELECT " ++ from_row ++ " LIMIT 9) WHERE o = 9",
        "SELECT o FROM (SELECT " ++ from_row ++ " UNION ALL SELECT 1, 2 ORDER BY e)",
        "SELECT x AND e FROM (SELECT 0 AS x, " ++ from_row ++ ")",
        "SELECT e FROM a LEFT JOIN (SELECT " ++ failing ++ " AS e) ON a.id = 9",
        // `z` is read first, and after the mistake once more in the written order. Then its rows are needed again and again.
        "SELECT e FROM a JOIN (SELECT " ++ from_row ++ " UNION ALL SELECT 5, id FROM a) z ON a.id = z.o",
        "SELECT * FROM (SELECT DISTINCT " ++ from_row ++ ") WHERE o + 0 = 9",
    });
}

test "subquery: it can stand wherever a table can" {
    try compareAll(&.{
        "SELECT * FROM a LEFT JOIN (SELECT k, 1 AS one FROM b WHERE k = 3) AS g ON a.k = g.k",
        "SELECT a.id, one FROM a LEFT JOIN (SELECT 1 AS one, k FROM b) z ON a.k = z.k WHERE one IS NULL",
        "SELECT a.id, one IS NULL FROM a LEFT JOIN (SELECT 1 AS one, k FROM b) z ON a.k = z.k",
        "SELECT a.id, z.id FROM a LEFT JOIN (SELECT b.id, b.k FROM b JOIN t ON b.id = t.id) z ON a.k = z.k",
        "SELECT a.id, z.id FROM a RIGHT JOIN (SELECT id + 1 AS id, k FROM b) z ON a.k = z.k",
        "SELECT a.id, z.id FROM a FULL JOIN (SELECT id, k FROM b ORDER BY id LIMIT 3) z ON a.k = z.k",
        "SELECT z.id, a.id FROM (SELECT id, k FROM b) z FULL JOIN a ON a.k = z.k",
        "SELECT * FROM a JOIN (SELECT k, y FROM b) USING (k)",
        "SELECT * FROM a NATURAL JOIN (SELECT k + 1 AS k, y FROM b)",
        "SELECT k, x, y FROM a NATURAL FULL JOIN (SELECT k, y FROM b)",
        "SELECT a.id, z.m FROM a LEFT JOIN (SELECT k, max(id) AS m FROM b GROUP BY k) z USING (k)",
        "SELECT x.id, y.id, z.n FROM a x, (SELECT * FROM a WHERE k) y, (SELECT n FROM t UNION SELECT 1) z WHERE x.k = y.k AND y.k = z.n",
        "SELECT count(*) FROM (SELECT * FROM a, b LEFT JOIN t USING (id)) CROSS JOIN (SELECT 1 UNION ALL SELECT 2)",
        "SELECT (SELECT 1) FROM a",
        // Inside and around groups, orders, and other operators.
        "SELECT k, count(*), min(y) FROM (SELECT k, NULL AS y FROM a UNION ALL SELECT k, y FROM b) GROUP BY k",
        "SELECT n FROM (SELECT count(*) AS n FROM a) GROUP BY n HAVING max(n) > 1",
        "SELECT x FROM (SELECT count(*) AS x FROM a) WHERE x = 3",
        "SELECT k, c FROM (SELECT k, count(*) AS c FROM a GROUP BY k) WHERE k = 1 AND c > 1",
        "SELECT DISTINCT x FROM (SELECT k AS x FROM a) EXCEPT SELECT x FROM (SELECT 2 AS x ORDER BY 1 LIMIT 1)",
        "SELECT group_concat(id) FROM (SELECT id FROM b ORDER BY id DESC)",
        "SELECT * FROM (SELECT k, id FROM b ORDER BY id DESC LIMIT 2 OFFSET 1)",
        "SELECT id FROM (SELECT id FROM a ORDER BY id DESC LIMIT 2), (SELECT 1 UNION ALL SELECT 2)",
        // The `LIMIT` of the innermost one is not about the join.
        "SELECT 1 FROM (SELECT * FROM (SELECT * FROM a ORDER BY id LIMIT 2)) x, t y",
        "SELECT * FROM (SELECT * FROM (SELECT * FROM a ORDER BY id LIMIT 2)) WHERE id = 3",
        "SELECT x FROM (SELECT x FROM (SELECT id AS x FROM a ORDER BY id LIMIT 2) UNION ALL SELECT 9) WHERE x > 1",
        "SELECT x FROM (SELECT x FROM (SELECT id AS x FROM a ORDER BY id LIMIT 2) UNION SELECT id FROM b) WHERE x > 1",
        // An order that is ignored, on the right side of a join in one of several `SELECT`s.
        "SELECT a.id, z.id, z.w FROM a LEFT JOIN (SELECT id, k + 1 AS w FROM (SELECT id, k FROM b ORDER BY k)) z ON a.id = z.id AND a.id > 2 UNION ALL SELECT 1, 2, 3",
        // A name that is used twice in an expression.
        "SELECT * FROM (SELECT CASE WHEN k <> 0 THEN y ELSE y END AS z FROM b UNION ALL SELECT 2)",
        "SELECT * FROM (SELECT 1 AS x WHERE 0)",
        "SELECT max(x) FROM (SELECT 1 AS x WHERE 0)",
    });
}

test "subquery: the rows come in the order of the ORDER BY inside, if there is no other" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "inner.db", combined_tables);
            var opened: Opened = undefined;
            try opened.init(space, "inner.db");
            defer opened.deinit();
            _ = try compare(arena, space, sqlite3, "inner.db", opened.db, &.{
                "SELECT * FROM (SELECT id, x FROM a ORDER BY x DESC, id)",
                "SELECT x FROM (SELECT x FROM a ORDER BY id DESC) LIMIT 2",
                "SELECT x || id FROM (SELECT * FROM (SELECT id, x FROM a ORDER BY x, id LIMIT 3)) WHERE id > 1",
                "SELECT x FROM (SELECT x FROM a UNION SELECT y FROM b ORDER BY 1 DESC LIMIT 4)",
                "SELECT group_concat(id, '') FROM (SELECT id, k FROM b ORDER BY id DESC) WHERE id <> 2",
                "SELECT x FROM (SELECT x FROM a ORDER BY id DESC) ORDER BY x LIMIT 2",
            }, .same);
        }
    }.run);
}

test "subquery: an index finds the rows through a SELECT" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "pages.db", large_tables);
            var opened: Opened = undefined;
            try opened.init(space, "pages.db");
            defer opened.deinit();
            // Each statement reads as many pages as the one without the `SELECT`, or with its condition inside.
            for ([_][2][]const u8{
                .{ "SELECT * FROM (SELECT * FROM g) WHERE id = 7", "SELECT * FROM g WHERE id = 7" },
                .{ "SELECT s FROM (SELECT id, k AS z, s FROM g WHERE s > '') WHERE z = 3", "SELECT s FROM g WHERE s > '' AND k = 3" },
                .{ "SELECT x.s, h.n FROM (SELECT * FROM g WHERE k = 3) x JOIN h ON h.s = x.s", "SELECT g.s, h.n FROM g JOIN h ON h.s = g.s WHERE k = 3" },
                .{ "SELECT z FROM h LEFT JOIN (SELECT s || '' AS z, id FROM g) ON id = n WHERE h.s < '00000020'", "SELECT g.s FROM h LEFT JOIN g ON id = n WHERE h.s < '00000020'" },
                .{ "SELECT * FROM (SELECT * FROM g UNION ALL SELECT * FROM g) WHERE id = 7", "SELECT * FROM g WHERE id = 7 UNION ALL SELECT * FROM g WHERE id = 7" },
                .{ "SELECT * FROM (SELECT DISTINCT k, s FROM g) WHERE k = 3", "SELECT DISTINCT k, s FROM g WHERE k = 3" },
                .{ "SELECT * FROM (SELECT k, count(*) FROM g GROUP BY k) WHERE k = 3", "SELECT k, count(*) FROM g WHERE k = 3" },
                // Only the first rows are read.
                .{ "SELECT * FROM (SELECT s FROM g UNION ALL SELECT s FROM h) LIMIT 5", "SELECT s FROM g LIMIT 5" },
                // The rows that are needed again are found only once.
                .{ "SELECT count(*) FROM h CROSS JOIN (SELECT DISTINCT k FROM g) x ON x.k = h.n", "SELECT count(*) FROM h CROSS JOIN g ON g.s = h.s" },
            }) |case| {
                errdefer std.debug.print("sql: {s}\n", .{case[0]});
                const pages = try query_tests.countPagesOf(&opened, case[0], .{});
                const expected = try query_tests.countPagesOf(&opened, case[1], .{});
                errdefer std.debug.print("{d} pages and not {d}\n", .{ pages, expected });
                try testing.expect(pages <= expected);
                if (std.mem.find(u8, case[0], " LIMIT ") == null) _ = try compare(arena, space, sqlite3, "pages.db", opened.db, &.{case[0]}, .any);
            }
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

test "subquery: with less room, a statement has the same answer or is refused" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "room.db", large_tables);
            var opened: Opened = undefined;
            try opened.init(space, "room.db");
            defer opened.deinit();
            var refused: usize = 0;
            var answered: usize = 0;
            // How often everything was read once more without an index.
            var retried: usize = 0;
            for ([_][]const u8{
                // The rows pass through, so nothing has to be kept but what is outside.
                "SELECT x FROM (SELECT {long} || s AS x, id FROM g WHERE k = 3 UNION ALL SELECT {long} || s, id FROM g WHERE k = 4)",
                "SELECT x FROM (SELECT {long} || s AS x, id FROM g WHERE k = 3 UNION ALL SELECT {long} || s, id FROM g WHERE k = 4) ORDER BY id LIMIT 15 OFFSET 2",
                "SELECT x, id FROM (SELECT DISTINCT {long} || s AS x, id FROM g WHERE k = 3) WHERE id > 200",
                "SELECT x FROM (SELECT x FROM (SELECT {long} || s AS x, id FROM g WHERE k = 3 ORDER BY id LIMIT 15) ORDER BY x LIMIT 9)",
                // All rows are kept, because they are needed again and again.
                "SELECT h.s, x FROM h CROSS JOIN (SELECT DISTINCT {long} || s AS x, k % 9 AS j FROM g WHERE id < 20) ON j = h.n WHERE h.s < '00000030'",
                "SELECT h.s, z.s FROM h LEFT JOIN (SELECT s, k FROM g UNION SELECT s, n FROM h) z ON z.s = h.s AND z.k < 5 WHERE h.n = 2",
                "SELECT z.s, count(*) FROM (SELECT s, k FROM g WHERE k < 9 LIMIT -1) z JOIN (SELECT n, max(s) AS m FROM h GROUP BY n) y ON z.k = y.n GROUP BY z.s",
                "SELECT x.id, z.s FROM (SELECT id, k FROM g WHERE id < 40 LIMIT -1) x FULL JOIN (SELECT s, n FROM h WHERE s < '00000030' LIMIT -1) z ON x.k = z.n",
                // It is read first as long as there is room for that, and then again in the written order.
                "SELECT g.s, x FROM g JOIN (SELECT {long} || s AS x, id AS i FROM g WHERE k = 3 UNION ALL SELECT {long} || s, n FROM h WHERE n = 2 AND s < '00000030') z ON g.id = z.i",
                "SELECT max(x) FROM (SELECT group_concat(s) AS x FROM (SELECT s, k FROM g ORDER BY id) GROUP BY k)",
            }) |form| {
                const sql = try std.mem.replaceOwned(u8, arena, form, "{long}", "'" ++ @as([3000]u8, @splat('y')) ++ "'");
                errdefer std.debug.print("sql: {s}\n", .{form});
                const expected = try answer(arena, opened.db, sql);
                try testing.expectEqual(null, expected.refusal);
                try testing.expect(expected.rows.len > 0);
                const pages = try query_tests.countPagesOf(&opened, sql, .{});
                for ([_]usize{ 1, 600, 4096, 9000, 16 * 1024, 32 * 1024, 64 * 1024, 100 * 1024, 200 * 1024, 1 << 20 }) |max_held| {
                    errdefer std.debug.print("max_held: {d}\n", .{max_held});
                    var steady = query_tests.steadyAllocator();
                    const db: *azito.Database = try .open(steady.allocator(), opened.file, .{ .max_held = max_held });
                    defer db.close();
                    const statement = try db.prepare(sql);
                    defer statement.deinit();
                    // What the first time leaves behind does not change the second one, also if that was stopped in between.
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
                            try testing.expectEqualDeep(try query_tests.sorted(arena, expected.rows), try query_tests.sorted(arena, outcome.rows));
                            answered += 1;
                            var stopped = try statement.query();
                            defer stopped.deinit();
                            _ = try stopped.next();
                        }
                    }
                    if (first.?.refusal == null) retried += @intFromBool(try query_tests.countPagesOf(&opened, sql, .{ .max_held = max_held }) > pages);
                }
                _ = try compare(arena, space, sqlite3, "room.db", opened.db, &.{sql}, .any);
            }
            errdefer std.debug.print("refused {d}, answered {d}, retried {d}\n", .{ refused, answered, retried });
            try testing.expect(refused > 20 and answered > 60 and retried > 2);
        }
    }.run);
}

test "subquery: rows that came in the order of an index are never mixed with those of another order" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "mixed.db", large_tables);
            var opened: Opened = undefined;
            try opened.init(space, "mixed.db");
            defer opened.deinit();
            // The `LIMIT` lets other rows with the same `k` through without the index, and the condition leaves fewer of these. So if only the second `SELECT` has too little room, the rows of the first one
            // could not be told from those that come after starting again without an index.
            const sql = "SELECT x FROM (SELECT id + 0 AS x FROM (SELECT id, k FROM g ORDER BY k DESC LIMIT 30) UNION ALL SELECT DISTINCT '" ++ @as([3000]u8, @splat('y')) ++ "' || s FROM g WHERE k = 3) WHERE x + 0 > 1000 OR x > 'a'";
            const ordered = try answer(arena, opened.db, sql);
            const sorted = try answer(arena, opened.db, try std.mem.replaceOwned(u8, arena, sql, "k FROM g ORDER", "k FROM g NOT INDEXED ORDER"));
            try testing.expect(ordered.rows.len > sorted.rows.len);
            var partial: usize = 0;
            for (0..60) |i| {
                const max_held = 1024 * (1 + 2 * i);
                errdefer std.debug.print("max_held: {d}\n", .{max_held});
                const db: *azito.Database = try .open(testing.allocator, opened.file, .{ .max_held = max_held });
                defer db.close();
                const outcome = try answer(arena, db, sql);
                if (outcome.refusal) |err| try testing.expectEqual(error.TooBig, err);
                partial += @intFromBool(outcome.refusal != null and outcome.rows.len > 20);
                if (outcome.rows.len < 11) continue;
                const expected = if (std.meta.eql(outcome.rows[10][0], ordered.rows[10][0])) ordered else sorted;
                if (outcome.refusal == null) try testing.expectEqual(expected.rows.len, outcome.rows.len);
                try testing.expectEqualDeep(expected.rows[0..outcome.rows.len], outcome.rows);
            }
            // Some of them have to fail in the second `SELECT`.
            try testing.expect(partial > 0);
        }
    }.run);
}

test "subquery: a prepared statement follows what sqlite3 changed since the last time" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            if (is_old) return;
            try create(arena, space, sqlite3, "live.db", combined_tables);
            var opened: Opened = undefined;
            try opened.init(space, "live.db");
            defer opened.deinit();
            const sql = "SELECT z.*, y.* FROM (SELECT * FROM a UNION ALL SELECT id, k, NULL FROM b) z LEFT JOIN (SELECT k, max(y) AS m FROM b GROUP BY k) y ON y.k = z.k WHERE z.x IS NOT 'P'";
            const statement = try opened.db.prepare(sql);
            defer statement.deinit();
            for ([_]struct { []const u8, ?anyerror }{
                .{ "SELECT 1", null },
                // The collation of a column, and then an index, are other ones.
                .{ "DROP TABLE a; CREATE TABLE a(id INTEGER PRIMARY KEY, k INT, x TEXT COLLATE nocase); INSERT INTO a VALUES (1, 1, 'p'), (2, 1, 'P'), (3, 3, 'q')", null },
                .{ "CREATE INDEX ax ON a(x)", null },
                .{ "ALTER TABLE a ADD COLUMN more", error.ColumnCountMismatch },
                .{ "ALTER TABLE a DROP COLUMN more; DELETE FROM b WHERE id = 2", null },
                .{ "ALTER TABLE b RENAME COLUMN y TO gone", error.UnknownColumn },
                .{ "ALTER TABLE b RENAME COLUMN gone TO y; DELETE FROM a", null },
            }) |case| {
                errdefer std.debug.print("{s}\n", .{case[0]});
                const result = try sqlite3.run(space, "live.db", &.{case[0]}, .{});
                defer result.deinit(space.gpa);
                try testing.expect(result.term.success());
                if (case[1]) |err| {
                    for (0..2) |_| try testing.expectError(err, statement.query());
                    continue;
                }
                const expected = try answer(arena, opened.db, sql);
                for (0..2) |_| try testing.expectEqualDeep(expected, try collect(arena, try statement.query()));
                _ = try compare(arena, space, sqlite3, "live.db", opened.db, &.{sql}, .any);
            }
        }
    }.run);
}

test "subquery: the values of variables count inside too, each time anew" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "bound.db", combined_tables);
            var opened: Opened = undefined;
            try opened.init(space, "bound.db");
            defer opened.deinit();
            const statement = try opened.db.prepare("SELECT x.id, y.id, :add FROM (SELECT id, k + :add AS k FROM a ORDER BY id LIMIT ?2) x JOIN (SELECT DISTINCT id, k FROM b) y ON x.k = y.k AND y.id >= ?3");
            defer statement.deinit();
            for ([_]struct { [3]i64, []const [2]i64 }{
                .{ .{ 0, 9, 0 }, &.{ .{ 1, 1 }, .{ 1, 2 }, .{ 4, 1 }, .{ 4, 2 } } },
                .{ .{ 1, 9, 0 }, &.{.{ 2, 3 }} },
                .{ .{ 0, 2, 2 }, &.{.{ 1, 2 }} },
                .{ .{ 0, 0, 0 }, &.{} },
                .{ .{ 0, 9, 0 }, &.{ .{ 1, 1 }, .{ 1, 2 }, .{ 4, 1 }, .{ 4, 2 } } },
            }) |case| {
                for (case[0], 1..) |value, number| try statement.bind(number, .{ .integer = value });
                const outcome = try collect(arena, try statement.query());
                try testing.expectEqual(null, outcome.refusal);
                try testing.expectEqual(case[1].len, outcome.rows.len);
                for (outcome.rows, case[1]) |row, expected| {
                    for (row, expected ++ .{case[0][0]}) |value, integer| try testing.expectEqual(integer, value.integer);
                }
            }
            try statement.bind(2, .{ .text = .{ .bytes = "x", .encoding = .utf8 } });
            try testing.expectEqual(error.DatatypeMismatch, (try collect(arena, try statement.query())).refusal.?);
        }
    }.run);
}

test "subquery: the statements of every seed have the answers of sqlite3" {
    try forEach(struct {
        fn run(_: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions compute conditions and columns in other places.
            if (is_old) return;
            var seen: query_tests.SeenAnswers = .{};
            for (0..seeds.count) |seed| {
                var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                var log: Io.Writer.Allocating = .init(arena);
                errdefer std.debug.print("{s}", .{log.written()});
                try query_tests.compareScript(arena, space, sqlite3, seed, try query_gen.generateSubqueries(arena, seed), &seen, &log.writer);
            }
            errdefer std.debug.print("{any}\n", .{seen});
            try testing.expectEqual(query_gen.subquery_count * seeds.count, seen.with_rows + seen.without_rows + seen.refused_at_start + seen.refused_later);
            // The comparison means little if some kinds of results never come up.
            try testing.expect(seen.with_rows > 25 * seeds.count);
            try testing.expect(seen.without_rows > 3 * seeds.count);
            try testing.expect(seen.refused_at_start > 2 * seeds.count);
            try testing.expect(seen.refused_later > seeds.count);
            try testing.expectEqual(0, seen.with_open_row);
        }
    }.run);
}
