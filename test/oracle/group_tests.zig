//! Tests that compare the answers and refusals of statements with `GROUP BY` and `HAVING` with those of the real sqlite3.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;
const forEach = @import("evaluate_tests.zig").forEach;
const Opened = @import("database_tests.zig").Opened;
const oracle = @import("sqlite3.zig");
const query_tests = @import("query_tests.zig");
const answer = query_tests.answer;
const statements = @import("statements.zig");
const Workspace = @import("workspace.zig").Workspace;

const tables =
    \\CREATE TABLE t(id INTEGER PRIMARY KEY, a, c TEXT COLLATE NOCASE, r TEXT COLLATE RTRIM, n INT);
    \\INSERT INTO t VALUES (1, 1, 'b', 'x', 5), (2, 1.0, 'Abc', 'x ', 9), (3, NULL, NULL, 'X', 2), (4, 'x', 'abc', NULL, 4);
    \\INSERT INTO t VALUES (5, 2, 'B', 'x', NULL), (6, NULL, 'c', 'y', 7), (7, x'31', NULL, 'X', 1), (8, '1', 'ABC', '', 3);
    \\CREATE TABLE k(v, a TEXT, b INT, PRIMARY KEY(b, a)) WITHOUT ROWID;
    \\INSERT INTO k VALUES (1, 'x', 2), ('two', 'y', 1), (NULL, 'z', 1);
    \\CREATE TABLE empty(id INTEGER PRIMARY KEY, a);
    \\CREATE TABLE third(id INTEGER PRIMARY KEY, a, b);
    \\INSERT INTO third VALUES (1, 1, 5), (2, 1, 4), (3, 2, -9223372036854775808), (4, 3, 2), (5, 0, 1);
;

const failing = "abs(-9223372036854775808)";
const too_big = "0x10000000000000000";

test "group: well-known differences have the answers of sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions refuse a `HAVING` without a `GROUP BY`, and give other values beside a `min` or `max`.
            if (is_old) return;
            try query_tests.create(arena, space, sqlite3, "known.db", tables);
            var opened: Opened = undefined;
            try opened.init(space, "known.db");
            defer opened.deinit();
            // The number is how many groups there are.
            const known = [_]struct { []const u8, usize }{
                .{ "SELECT a FROM empty GROUP BY a", 0 },
                .{ "SELECT count(*) FROM empty GROUP BY a", 0 },
                .{ "SELECT count(*) FROM empty GROUP BY 'a'", 0 },
                .{ "SELECT count(*) FROM empty HAVING count(*) = 0", 1 },
                .{ "SELECT count(*) FROM empty HAVING count(*) > 0", 0 },
                .{ "SELECT count(*) FROM t HAVING 0", 0 },
                .{ "SELECT count(*) FROM t HAVING sum(n)", 1 },
                .{ "SELECT count(*), sum(n) FROM t WHERE id > 3 HAVING NULL", 0 },
                .{ "SELECT count(*) HAVING 1", 1 },
                .{ "SELECT c, count(*) FROM t GROUP BY c", 4 },
                .{ "SELECT c COLLATE BINARY, count(*) FROM t GROUP BY c COLLATE BINARY", 7 },
                .{ "SELECT c, count(*) FROM t WHERE c <> 'c' OR c IS NULL GROUP BY c || ''", 6 },
                .{ "SELECT r, count(*) FROM t GROUP BY r", 5 },
                .{ "SELECT count(*) FROM t GROUP BY 'a'", 1 },
                .{ "SELECT count(*) FROM t GROUP BY 1 + 1", 1 },
                .{ "SELECT count(*) FROM t GROUP BY NULL, '2'", 1 },
                .{ "SELECT a, typeof(a), count(*), sum(n) FROM t GROUP BY a", 6 },
                // By a name, a number, and an expression.
                .{ "SELECT typeof(a) AS g, count(*) FROM t GROUP BY g", 5 },
                .{ "SELECT count(*), typeof(a) FROM t GROUP BY 2", 5 },
                .{ "SELECT count(*), typeof(a) FROM t GROUP BY typeof(a)", 5 },
                .{ "SELECT n AS a, count(*) FROM t GROUP BY a", 6 },
                .{ "SELECT c AS g, r AS h, count(*) FROM t GROUP BY g, h", 6 },
                .{ "SELECT id % 3 AS g, max(n), min(c), avg(n), total(n), count(DISTINCT c) FROM t GROUP BY g", 3 },
                .{ "SELECT count(*) AS n, id / 3 AS g FROM t GROUP BY g HAVING count(*) = 3", 2 },
                .{ "SELECT c COLLATE rtrim AS g, count(*) FROM t GROUP BY g", 7 },
                .{ "SELECT 1 FROM t GROUP BY c", 4 },
                .{ "SELECT 1, count(*) GROUP BY 1", 1 },
                .{ "SELECT 5 WHERE 0 GROUP BY 1", 0 },
                .{ "SELECT b, count(*), max(v) FROM k GROUP BY b", 2 },
                .{ "SELECT id, count(*) FROM t GROUP BY id", 8 },
                .{ "SELECT rowid, a FROM t GROUP BY a, rowid", 8 },
                // Beside a function, the value of a term is that of the first row, unless it is only a column.
                .{ "SELECT +c, c, max(id) FROM t GROUP BY 1", 4 },
                .{ "SELECT +c, +c, max(id) FROM t GROUP BY 1", 4 },
                .{ "SELECT +c, +c, max(id) FROM t GROUP BY +c", 4 },
                .{ "SELECT +c, +c, max(id) FROM t GROUP BY 1, 2, +c", 4 },
                .{ "SELECT (+c) COLLATE rtrim AS g, max(id) FROM t GROUP BY g COLLATE nocase", 4 },
                .{ "SELECT DISTINCT a + 0, max(id) > 5 FROM t GROUP BY 1", 4 },
                .{ "SELECT a, id, n, min(id) FROM t GROUP BY a", 6 },
                .{ "SELECT c, id, max(n) FROM t GROUP BY c", 4 },
                .{ "SELECT c, id FROM t GROUP BY c HAVING max(n) > 3", 3 },
                .{ "SELECT c, id FROM t GROUP BY c ORDER BY min(n)", 4 },
                .{ "SELECT c, id, max(n) FROM t GROUP BY c HAVING min(n) > 0 ORDER BY max(n)", 4 },
                .{ "SELECT c, id, max(DISTINCT n) FROM t GROUP BY c", 4 },
                // The conditions of the HAVING.
                .{ "SELECT a, count(*) FROM t GROUP BY a HAVING typeof(a) = 'real'", 0 },
                .{ "SELECT a, count(*) FROM t GROUP BY a HAVING typeof(a) = 'integer' AND count(*) = 1", 1 },
                .{ "SELECT a, count(*) FROM t GROUP BY a HAVING (typeof(a) = 'integer') COLLATE nocase", 2 },
                .{ "SELECT a, count(*) FROM t GROUP BY a HAVING typeof(a) = 'real' OR count(*) = 9", 0 },
                .{ "SELECT c, count(*) FROM t GROUP BY c HAVING c = 'ABC'", 1 },
                .{ "SELECT c, count(*) FROM t GROUP BY c HAVING (c COLLATE binary) = 'ABC'", 0 },
                .{ "SELECT c, count(*) FROM t GROUP BY c COLLATE binary HAVING c = 'ABC'", 3 },
                .{ "SELECT c, count(*) FROM t GROUP BY c, a HAVING typeof(a) <> 'real' AND c = 'abc'", 2 },
                .{ "SELECT a AS g, count(*) AS m FROM t GROUP BY g HAVING m > 1 AND g IS NOT NULL", 1 },
                .{ "SELECT id, count(*) FROM t GROUP BY id HAVING id > 5", 3 },
                .{ "SELECT id, count(*) FROM t WHERE id < 7 GROUP BY id HAVING id IN (5, 6, 7) AND n", 1 },
                .{ "SELECT c, n FROM t GROUP BY c HAVING n > 4", 3 },
                .{ "SELECT count(*) FROM t GROUP BY c HAVING NULL", 0 },
                .{ "SELECT count(*) FROM t GROUP BY c HAVING count(*) > 1 OR " ++ failing ++ " LIMIT 1", 1 },
                // What comes after the groups.
                .{ "SELECT DISTINCT count(*) FROM t GROUP BY c ORDER BY 1", 3 },
                .{ "SELECT DISTINCT count(*) > 1 FROM t GROUP BY c", 2 },
                .{ "SELECT c, count(*) FROM t GROUP BY c ORDER BY c DESC", 4 },
                .{ "SELECT c, count(*) FROM t GROUP BY c ORDER BY c NULLS LAST", 4 },
                .{ "SELECT c, count(*) FROM t GROUP BY c ORDER BY c DESC NULLS FIRST LIMIT 2", 2 },
                .{ "SELECT c, a, count(*) FROM t GROUP BY c, a ORDER BY c DESC, a", 8 },
                .{ "SELECT c, a, count(*) FROM t GROUP BY c, a ORDER BY a, c DESC", 8 },
                .{ "SELECT c, count(*) FROM t GROUP BY c ORDER BY count(*) DESC, c", 4 },
                .{ "SELECT c FROM t GROUP BY c ORDER BY sum(n) DESC LIMIT 2 OFFSET 1", 2 },
                .{ "SELECT c, count(*) FROM t GROUP BY c LIMIT 2", 2 },
                .{ "SELECT c, count(*) FROM t GROUP BY c LIMIT 2 OFFSET 3", 1 },
                .{ "SELECT c, count(*) FROM t GROUP BY c HAVING count(*) > 1 LIMIT 9 OFFSET 1", 2 },
                .{ "SELECT c, count(*) FROM t GROUP BY c LIMIT 0", 0 },
                .{ "SELECT id, n FROM t GROUP BY id ORDER BY id DESC LIMIT 2", 2 },
                .{ "SELECT id, n FROM t GROUP BY n, id ORDER BY n, id", 8 },
                .{ "SELECT id, n FROM t GROUP BY id, n ORDER BY id DESC, n", 8 },
                .{ "SELECT id, n FROM t GROUP BY id ORDER BY n DESC LIMIT 3", 3 },
            };
            var sources: [known.len][]const u8 = undefined;
            for (known, &sources) |case, *source| {
                errdefer std.debug.print("sql: {s}\n", .{case[0]});
                source.* = case[0];
                const outcome = try answer(arena, opened.db, case[0]);
                errdefer std.debug.print("azito: {any}\n", .{outcome});
                try testing.expectEqual(null, outcome.refusal);
                try testing.expectEqual(case[1], outcome.rows.len);
            }
            _ = try query_tests.compare(arena, space, sqlite3, "known.db", opened.db, &sources, .same);
        }
    }.run);
}

test "group: what sqlite3 refuses is refused for the same reason, after the same rows" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions compute some parts at other times.
            if (is_old) return;
            try query_tests.create(arena, space, sqlite3, "known.db", tables);
            var opened: Opened = undefined;
            try opened.init(space, "known.db");
            defer opened.deinit();
            // Each statement gives one column. The number is how many rows come before the refusal.
            const cases = [_]struct { ?query_tests.Error, usize, []const u8 }{
                .{ error.MisusedHaving, 0, "SELECT id FROM t HAVING id > 2" },
                .{ error.MisusedHaving, 0, "SELECT 1 FROM t HAVING count(*) > 0" },
                .{ error.MisusedHaving, 0, "SELECT 1 FROM t WHERE nope HAVING 1 ORDER BY count(*)" },
                .{ error.MisusedHaving, 0, "SELECT 1 HAVING 1" },
                .{ error.OutOfRange, 0, "SELECT id FROM t GROUP BY 2" },
                .{ error.OutOfRange, 0, "SELECT id FROM t GROUP BY id, 0" },
                .{ error.OutOfRange, 0, "SELECT id FROM empty GROUP BY -1" },
                .{ error.MisusedAggregate, 0, "SELECT id FROM t GROUP BY count(*)" },
                .{ error.MisusedAlias, 0, "SELECT count(*) AS n FROM t GROUP BY 1" },
                .{ error.MisusedAlias, 0, "SELECT count(*) AS z FROM t GROUP BY z" },
                .{ error.MisusedAggregate, 0, "SELECT id FROM t WHERE count(*) GROUP BY a" },
                .{ error.MisusedAggregate, 0, "SELECT id FROM t GROUP BY a HAVING sum(count(*))" },
                .{ error.MisusedAlias, 0, "SELECT count(*) AS z FROM t GROUP BY a HAVING sum(z)" },
                .{ error.UnknownColumn, 0, "SELECT id FROM t GROUP BY nope" },
                .{ error.UnknownColumn, 0, "SELECT id FROM t GROUP BY a HAVING nope" },
                .{ error.UnknownFunction, 0, "SELECT id FROM t GROUP BY nope(1)" },
                .{ error.UnknownFunction, 0, "SELECT id FROM t GROUP BY a HAVING nope(1)" },
                .{ error.UnknownCollation, 0, "SELECT id FROM empty GROUP BY a COLLATE nope" },
                .{ error.UnknownCollation, 0, "SELECT DISTINCT id COLLATE nope FROM empty GROUP BY a" },
                .{ error.UnknownCollation, 0, "SELECT id FROM empty GROUP BY a HAVING max(a COLLATE nope)" },
                .{ error.HexTooBig, 0, "SELECT id FROM empty GROUP BY " ++ too_big },
                .{ error.HexTooBig, 0, "SELECT id FROM empty GROUP BY a HAVING " ++ too_big },
                .{ error.HexTooBig, 0, "SELECT id FROM empty GROUP BY a HAVING count(*) > " ++ too_big },
                .{ error.HexTooBig, 0, "SELECT id FROM empty GROUP BY a HAVING 0 AND sum(" ++ too_big ++ ")" },
                .{ null, 0, "SELECT id FROM empty GROUP BY a HAVING 0 AND count(*) > " ++ too_big },
                .{ null, 0, "SELECT count(*) FROM empty HAVING 0 AND count(*) > " ++ too_big },
                .{ error.HexTooBig, 0, "SELECT id FROM empty GROUP BY a ORDER BY " ++ too_big },
                .{ error.WrongArgumentCount, 0, "SELECT id FROM t GROUP BY a HAVING sum()" },
                .{ error.DatatypeMismatch, 0, "SELECT id FROM t GROUP BY a LIMIT 'x'" },
                // The argument of a function is computed for one group after the other.
                .{ error.IntegerOverflow, 2, "SELECT sum(abs(b)) FROM third GROUP BY a" },
                .{ null, 2, "SELECT sum(abs(b)) FROM third GROUP BY a LIMIT 2" },
                .{ error.IntegerOverflow, 0, "SELECT sum(abs(b)) FROM third GROUP BY a LIMIT 1 OFFSET 2" },
                .{ null, 1, "SELECT sum(abs(b)) FROM third GROUP BY a ORDER BY a DESC LIMIT 1" },
                .{ error.IntegerOverflow, 1, "SELECT sum(abs(b)) FROM third GROUP BY a ORDER BY a DESC" },
                .{ error.IntegerOverflow, 0, "SELECT sum(abs(b)) FROM third GROUP BY a ORDER BY a NULLS LAST" },
                .{ error.IntegerOverflow, 0, "SELECT sum(abs(b)) FROM third GROUP BY a ORDER BY count(*) LIMIT 1" },
                .{ error.IntegerOverflow, 2, "SELECT 1 FROM third GROUP BY a HAVING sum(abs(b))" },
                .{ error.IntegerOverflow, 0, "SELECT 1 FROM third GROUP BY a HAVING 0 AND sum(abs(b))" },
                .{ error.IntegerOverflow, 0, "SELECT count(DISTINCT abs(b)) FROM third GROUP BY a HAVING false" },
                .{ null, 0, "SELECT count(DISTINCT abs(b)) FROM third GROUP BY a HAVING 0.0" },
                .{ error.IntegerOverflow, 0, "SELECT sum(abs(b)) FROM third GROUP BY a HAVING abs(a + 1) IN ()" },
                .{ error.IntegerOverflow, 0, "SELECT sum(abs(b)) FROM third GROUP BY a HAVING abs(1) IN ()" },
                .{ null, 0, "SELECT sum(abs(b)) FROM third GROUP BY a HAVING abs(a) IN () AND a > 5" },
                .{ null, 0, "SELECT sum(abs(b)) FROM third GROUP BY a HAVING 0 = 1" },
                .{ null, 1, "SELECT sum(abs(b)) FROM third GROUP BY a HAVING a = 1" },
                .{ null, 1, "SELECT sum(abs(b)) FROM third GROUP BY a HAVING a < 2 AND count(*) = 2" },
                .{ error.IntegerOverflow, 1, "SELECT sum(9223372036854775807) FROM third GROUP BY a" },
                .{ error.IntegerOverflow, 0, "SELECT sum(9223372036854775807) FROM third GROUP BY a LIMIT 9 OFFSET 3" },
                // The columns are computed only for a group that is given.
                .{ error.IntegerOverflow, 2, "SELECT abs(b) FROM third GROUP BY a" },
                .{ null, 1, "SELECT abs(b) FROM third GROUP BY a LIMIT 5 OFFSET 3" },
                .{ error.IntegerOverflow, 0, "SELECT DISTINCT abs(b) FROM third GROUP BY a LIMIT 5 OFFSET 3" },
                .{ null, 3, "SELECT abs(b) FROM third GROUP BY a HAVING b > 0" },
                // The terms and the conditions are computed for every row before there are groups.
                .{ error.IntegerOverflow, 0, "SELECT 1 FROM third GROUP BY abs(b)" },
                .{ error.IntegerOverflow, 0, "SELECT 1 FROM third WHERE abs(b) GROUP BY a LIMIT 1" },
                .{ error.IntegerOverflow, 0, "SELECT 1 FROM third GROUP BY b HAVING abs(b)" },
                .{ error.IntegerOverflow, 0, "SELECT 1 FROM third GROUP BY " ++ failing },
                .{ null, 0, "SELECT 1 FROM empty GROUP BY " ++ failing },
                .{ error.IntegerOverflow, 0, "SELECT 1 FROM empty GROUP BY a HAVING " ++ failing },
                .{ error.IntegerOverflow, 0, "SELECT 1 FROM third GROUP BY a ORDER BY " ++ failing },
                .{ error.IntegerOverflow, 0, "SELECT 1 GROUP BY 1 ORDER BY " ++ failing },
                .{ null, 1, "SELECT count(*) ORDER BY " ++ failing },
                // By the rowid, each row is a group, and is given when the next one is found.
                .{ error.IntegerOverflow, 1, "SELECT id FROM third WHERE abs(b) GROUP BY id" },
                .{ null, 1, "SELECT id FROM third WHERE abs(b) GROUP BY id LIMIT 1" },
                .{ error.IntegerOverflow, 1, "SELECT id FROM third WHERE abs(b) GROUP BY id LIMIT 2" },
                .{ error.IntegerOverflow, 1, "SELECT id FROM third GROUP BY abs(b), id" },
                .{ error.IntegerOverflow, 1, "SELECT id FROM third WHERE abs(b) GROUP BY a, id" },
                .{ error.IntegerOverflow, 0, "SELECT id FROM third WHERE abs(b) GROUP BY a, id ORDER BY a, id" },
                .{ error.IntegerOverflow, 1, "SELECT id FROM third WHERE abs(b) GROUP BY id ORDER BY id DESC" },
                .{ null, 1, "SELECT id FROM third WHERE abs(b) GROUP BY id ORDER BY id DESC LIMIT 1" },
                .{ error.IntegerOverflow, 0, "SELECT id FROM third WHERE abs(b) GROUP BY id ORDER BY id DESC, a" },
                .{ error.IntegerOverflow, 2, "SELECT sum(abs(b)) FROM third GROUP BY id" },
                .{ null, 2, "SELECT sum(abs(b)) FROM third GROUP BY id LIMIT 2" },
                .{ null, 2, "SELECT sum(abs(b)) FROM third GROUP BY id HAVING id < 3" },
                .{ null, 2, "SELECT id FROM third WHERE abs(b) GROUP BY id HAVING id > 3" },
                // With a HAVING, all rows are read, even for the largest rowid.
                .{ null, 1, "SELECT max(id) FROM third WHERE abs(b)" },
                .{ error.IntegerOverflow, 0, "SELECT max(id) FROM third WHERE abs(b) HAVING 1" },
                .{ error.IntegerOverflow, 0, "SELECT count(*) FROM third HAVING sum(abs(b))" },
                .{ error.IntegerOverflow, 0, "SELECT count(*) FROM third HAVING " ++ failing },
                .{ null, 0, "SELECT " ++ failing ++ " + count(*) FROM third HAVING 0" },
            };
            var list: [cases.len]statements.Statement = undefined;
            for (&list, cases) |*statement, case| statement.* = .{ .sql = case[2], .columns = 1 };
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}", .{log.written()});
            const answers = try statements.run(arena, space, sqlite3, "known.db", &list, &log.writer);
            for (cases, answers) |case, expected| {
                const refusal, const row_count, const sql = case;
                const outcome = try answer(arena, opened.db, sql);
                errdefer std.debug.print("sql: {s}\nsqlite3: {any} {?s}\nazito: {any}\n", .{ sql, expected.rows, expected.refusal, outcome });
                try testing.expectEqual(refusal, outcome.refusal);
                if (outcome.refusal) |err| try query_tests.expectReason(err, expected.refusal) else try testing.expectEqual(null, expected.refusal);
                try testing.expectEqual(row_count, outcome.rows.len);
                try testing.expectEqualDeep(expected.rows, outcome.rows);
            }
        }
    }.run);
}

test "group: the conditions of a HAVING are computed before there are groups only if sqlite3 does so" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions choose other conditions.
            if (is_old) return;
            // The argument of the function is refused for the only row. No condition here is true for it, so this is noticed only if the
            // condition is computed for the group.
            try query_tests.create(arena, space, sqlite3, "one.db",
                \\CREATE TABLE t(a, b, s TEXT, c TEXT COLLATE NOCASE, d INT);
                \\INSERT INTO t VALUES (0, 0, '0', '0', 0);
            );
            var opened: Opened = undefined;
            try opened.init(space, "one.db");
            defer opened.deinit();
            const forms = [_][]const u8{
                "X",                        "X = 1",                  "2 < X",                      "X IS 5",                     "X IS NULL",                      "X IN (1, 2)",            "3 IN (1, X)",           "X BETWEEN 1 AND 2",
                "NOT (X = 0)",              "X = 1 OR X > 5",         "abs(X = 1)",                 "(X = 1) COLLATE nocase",     "(X = 1) IS TRUE",                "X COLLATE nocase = 'x'", "X COLLATE rtrim = 'x'", "abs(X)",
                "X + 0",                    "-X",                     "+X",                         "~X = 5",                     "(X || 'x') = 1",                 "X LIKE 'x'",             "X IS TRUE",             "X IS NOT FALSE",
                "CASE X WHEN 7 THEN 1 END", "CASE WHEN X THEN 1 END", "CASE WHEN X = 1 THEN 1 END", "CASE WHEN X = 1 THEN X END", "CAST(X AS INT)",                 "X = 1 + abs(X)",         "abs(X COLLATE nocase)", "coalesce(X = 1, X)",
                "X IN (5, X + 1)",          "X AND abs(X)",           "X = 1 AND count(*)",         "abs(X) IN ()",               "(X = 1 AND count(*)) COLLATE x",
            };
            const terms = [_][]const u8{ "a", "s", "c", "d", "a COLLATE binary", "c COLLATE binary", "s COLLATE rtrim", "a + 0", "CAST(a AS TEXT)", "a || ''", "+s", "abs(a)", "a, a COLLATE nocase", "a = 5, a", "s, a" };
            var list: std.ArrayList(statements.Statement) = .empty;
            for (terms) |term| for (forms) |form| {
                const first = term[0 .. std.mem.findScalar(u8, term, ',') orelse term.len];
                const value = try std.fmt.allocPrint(arena, "({s})", .{first});
                const having = try std.mem.replaceOwned(u8, arena, form, "X", value);
                try list.append(arena, .{ .sql = try std.fmt.allocPrint(arena, "SELECT sum(abs(-9223372036854775807 - 1 - b)) FROM t GROUP BY {s} HAVING {s}", .{ term, having }), .columns = 1 });
            };
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}", .{log.written()});
            const answers = try statements.run(arena, space, sqlite3, "one.db", list.items, &log.writer);
            var refused: usize = 0;
            for (list.items, answers) |statement, expected| {
                const outcome = try answer(arena, opened.db, statement.sql);
                errdefer std.debug.print("sql: {s}\nsqlite3: {any} {?s}\nazito: {any}\n", .{ statement.sql, expected.rows, expected.refusal, outcome });
                try query_tests.expectSameOrder(arena, expected.rows, expected.refusal, outcome);
                refused += @intFromBool(outcome.refusal != null);
            }
            // The comparison means little if all are refused, or none.
            try testing.expect(refused > 100);
            try testing.expect(list.items.len - refused > 100);
        }
    }.run);
}
