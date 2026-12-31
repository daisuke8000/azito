//! Tests that compare the answers and refusals of statements with aggregate functions with those of the real sqlite3.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;
const azito = @import("azito");
const forEach = @import("evaluate_tests.zig").forEach;
const Opened = @import("database_tests.zig").Opened;
const oracle = @import("sqlite3.zig");
const query_tests = @import("query_tests.zig");
const answer = query_tests.answer;
const seeds = @import("seeds.zig");
const statements = @import("statements.zig");
const Value = azito.record.Value;
const writeValue = @import("compare_tests.zig").writeValue;
const Workspace = @import("workspace.zig").Workspace;

const tables =
    \\CREATE TABLE t(id INTEGER PRIMARY KEY, x, c TEXT COLLATE NOCASE, r REAL);
    \\INSERT INTO t VALUES (-4, x'00', 'b', 2), (1, 'b', 'B', NULL), (2, 'a', 'a', -1.5), (3, NULL, 'C', 2), (5, 7, 'A ', 1e300);
    \\CREATE TABLE d(id INTEGER PRIMARY KEY, a, b);
    \\INSERT INTO d VALUES (1, 5, 1), (2, 5, 9), (3, 1, 9), (4, NULL, NULL), (5, 1, 0);
    \\CREATE TABLE k(v, a TEXT, b INT, PRIMARY KEY(b, a)) WITHOUT ROWID;
    \\INSERT INTO k VALUES (1, 'x', 2), ('two', 'y', 1), (NULL, 'z', 1);
    \\CREATE TABLE nulls(id INTEGER PRIMARY KEY, a);
    \\INSERT INTO nulls VALUES (1, NULL), (2, NULL), (3, NULL);
    \\CREATE TABLE empty(a, id INTEGER PRIMARY KEY);
    \\CREATE TABLE big(a);
    \\INSERT INTO big VALUES (9223372036854775807), (1), (2);
    \\CREATE TABLE mixed(a);
    \\INSERT INTO mixed VALUES (9223372036854775807), (1), (0.5);
    \\CREATE TABLE words(a);
    \\INSERT INTO words VALUES ('abc'), ('2');
    \\CREATE TABLE digits(a);
    \\INSERT INTO digits VALUES ('3'), ('2');
    \\CREATE TABLE huge(a);
    \\INSERT INTO huge VALUES (1e100), (1.0), (-1e100);
    \\CREATE TABLE infinite(a);
    \\INSERT INTO infinite VALUES (1e999), (-1e999);
    \\CREATE TABLE ones(a);
    \\INSERT INTO ones VALUES (1), (1.0);
    \\CREATE TABLE real_ones(a);
    \\INSERT INTO real_ones VALUES (1.0), (1);
    \\CREATE TABLE third(id INTEGER PRIMARY KEY, a);
    \\INSERT INTO third VALUES (1, 1), (2, 2), (3, -9223372036854775808), (4, 4), (5, 5);
;

fn real(value: f64) statements.Value {
    return .{ .real = @bitCast(value) };
}

test "aggregate: well-known differences have the answers of sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions add real numbers in another way.
            if (is_old) return;
            try query_tests.create(arena, space, sqlite3, "known.db", tables);
            var opened: Opened = undefined;
            try opened.init(space, "known.db");
            defer opened.deinit();
            const zero: statements.Value = .{ .integer = 0 };
            const one: statements.Value = .{ .integer = 1 };
            const five: statements.Value = .{ .integer = 5 };
            const known = [_]struct { []const u8, []const statements.Value }{
                .{ "SELECT count(*), sum(a), total(a), avg(a), min(a), max(a) FROM empty", &.{ zero, .null, real(0), .null, .null, .null } },
                .{ "SELECT sum(a) FROM mixed", &.{real(0x1p63)} },
                .{ "SELECT sum(a) FROM words", &.{real(2)} },
                .{ "SELECT sum(a) FROM digits", &.{five} },
                .{ "SELECT sum(a) FROM huge", &.{real(1)} },
                .{ "SELECT sum(a) FROM infinite", &.{.null} },
                .{ "SELECT max(a), min(a) FROM ones", &.{ one, one } },
                .{ "SELECT max(a), min(a) FROM real_ones", &.{ real(1), real(1) } },
                .{ "SELECT max(1, 1.0)", &.{one} },
                .{ "SELECT max(1.0, 1)", &.{real(1)} },
                .{ "SELECT id, max(id) FROM t", &.{ five, five } },
                .{ "SELECT id, count(*) FROM t", &.{ .{ .integer = -4 }, five } },
                .{ "SELECT count(), COUNT(*) FROM t", &.{ five, five } },
                .{ "SELECT count(*)", &.{one} },
                .{ "SELECT count(*) WHERE 0", &.{zero} },
                // Of several, the last one decides, and one that was there before is not a new one.
                .{ "SELECT id, max(a), min(a) FROM d", &.{ .{ .integer = 3 }, five, one } },
                .{ "SELECT id, min(a), max(a) FROM d", &.{ one, one, five } },
                .{ "SELECT id, max(a), min(a), MAX(a) FROM d", &.{ .{ .integer = 3 }, five, one, five } },
                .{ "SELECT id, count(*) FROM d ORDER BY min(a)", &.{ .{ .integer = 3 }, five } },
                // A value that the DISTINCT leaves out moves the row on, if the one before it was new.
                .{ "SELECT id, max(DISTINCT a) FROM d", &.{ .{ .integer = 2 }, five } },
                .{ "SELECT id, min(DISTINCT a) FROM d", &.{ .{ .integer = 3 }, one } },
                .{ "SELECT id, max(a) FROM nulls", &.{ .{ .integer = 3 }, .null } },
                .{ "SELECT count(DISTINCT a), sum(DISTINCT a), avg(DISTINCT a) FROM d", &.{ .{ .integer = 2 }, .{ .integer = 6 }, real(3) } },
            };
            var sources: std.ArrayList([]const u8) = .empty;
            for (known) |case| {
                errdefer std.debug.print("sql: {s}\n", .{case[0]});
                const outcome = try answer(arena, opened.db, case[0]);
                try testing.expectEqual(null, outcome.refusal);
                try testing.expectEqualDeep(&[_][]const statements.Value{case[1]}, outcome.rows);
                try sources.append(arena, case[0]);
            }
            try sources.appendSlice(arena, &.{
                "SELECT *, count(*) FROM t",                                                                            "SELECT a, id, a IS NULL, id IS NULL, coalesce(a, 5), count(*) FROM empty",
                "SELECT *, max(a) FROM empty",                                                                          "SELECT id, count(*) FROM t WHERE 0",
                "SELECT id, sum(id) + id, id || count(*) FROM t",                                                       "SELECT id, max(x), min(c), avg(r) FROM t WHERE id > 1",
                "SELECT count(c), count(DISTINCT c), count(DISTINCT c COLLATE binary), count(DISTINCT c || '') FROM t", "SELECT max(c), max(c COLLATE binary), min(c), min(c || '') FROM t",
                "SELECT max(c) = 'c', max(c COLLATE nocase) = 'c', max(c) = 'c' COLLATE nocase FROM t",                 "SELECT count(*) = '5', CAST(sum(id) AS INT) = '7', id = '-4' FROM t",
                "SELECT typeof(max(r)), typeof(max(id)), typeof(sum(r)), typeof(sum(id)) FROM t",                       "SELECT true AND count(*), NOT count(*), count(*) IS true, CASE count(*) WHEN 5 THEN 'y' END, count(*) BETWEEN 1 AND 9, -count(*) FROM t",
                "SELECT max(1, sum(id), max(id)), max(1, count(*)) FROM t",                                             "SELECT count(ALL id), sum(ALL id) FROM t",
                "SELECT count(*), sum(5), max(2), min('a')",                                                            "SELECT count(*), sum(5), max(2), min('a') WHERE NULL",
                "SELECT a, max(v), count(*) FROM k",                                                                    "SELECT v, a FROM k ORDER BY a",
                "SELECT x, max(id) FROM t WHERE id < 3",                                                                "SELECT x, max(id) FROM t WHERE id IN (3, -4, 9)",
                "SELECT x, min(id) FROM t WHERE id >= 2",                                                               "SELECT x, min(id), max(id) FROM t WHERE id BETWEEN 1 AND 3",
                "SELECT DISTINCT count(*) FROM t ORDER BY 1 DESC LIMIT 3",                                              "SELECT count(*) FROM t LIMIT 1 OFFSET 1",
                "SELECT count(*) FROM t LIMIT 0",                                                                       "SELECT count(*) AS n FROM t ORDER BY n + 1, id",
                "SELECT count(*) FROM t WHERE count(*) OR 1",                                                           "SELECT id FROM t ORDER BY count(*) OR 1",
                "SELECT 1 ORDER BY count(*)",                                                                           "SELECT sum(x COLLATE nope) FROM t",
                "SELECT max(x) COLLATE nope FROM t",
            });
            for (sources.items) |sql| {
                errdefer std.debug.print("sql: {s}\n", .{sql});
                try testing.expectEqual(null, (try answer(arena, opened.db, sql)).refusal);
            }
            _ = try query_tests.compare(arena, space, sqlite3, "known.db", opened.db, sources.items, .same);
        }
    }.run);
}

test "aggregate: what sqlite3 refuses is refused for the same reason" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions compute some parts at other times.
            if (is_old) return;
            try query_tests.create(arena, space, sqlite3, "known.db", tables);
            var opened: Opened = undefined;
            try opened.init(space, "known.db");
            defer opened.deinit();
            const failing = "abs(-9223372036854775808)";
            const too_big = "0x10000000000000000";
            // These are compared as statements alone. `null` is for those that are answered after all.
            const cases = [_]struct { ?query_tests.Error, []const u8 }{
                .{ error.IntegerOverflow, "SELECT sum(a) FROM big" },
                .{ null, "SELECT total(a), avg(a) FROM big" },
                .{ error.IntegerOverflow, "SELECT count(*) FROM big ORDER BY sum(a)" },
                .{ error.IntegerOverflow, "SELECT count(*), sum(a) FROM big LIMIT 1 OFFSET 1" },
                .{ null, "SELECT count(*), sum(a) FROM big LIMIT 0" },
                .{ error.IntegerOverflow, "SELECT 0 AND sum(a) FROM big" },
                .{ error.IntegerOverflow, "SELECT sum(a) IN () FROM big" },
                .{ null, "SELECT count(*), " ++ failing ++ " FROM t LIMIT 1 OFFSET 1" },
                .{ null, "SELECT count(*) FROM t ORDER BY " ++ failing },
                .{ error.IntegerOverflow, "SELECT count(*), " ++ failing ++ " FROM empty" },
                .{ null, "SELECT sum(" ++ failing ++ ") FROM empty" },
                .{ error.IntegerOverflow, "SELECT sum(1) FROM empty WHERE " ++ failing },
                .{ error.MisusedAggregate, "SELECT 1 FROM t WHERE count(*) > 0" },
                .{ error.MisusedAggregate, "SELECT count(*) FROM t WHERE count(*) > 0" },
                .{ error.MisusedAggregate, "SELECT count(*) FROM t WHERE 0 AND count(*)" },
                .{ error.MisusedAggregate, "SELECT count(*) FROM t WHERE sum(id) IN ()" },
                .{ error.MisusedAggregate, "SELECT sum(count(*)) FROM t" },
                .{ error.MisusedAggregate, "SELECT id FROM t ORDER BY count(*)" },
                .{ error.MisusedAggregate, "SELECT id FROM t ORDER BY id, count(*)" },
                .{ error.MisusedAggregate, "SELECT id FROM t ORDER BY id DESC, abs(max(5))" },
                .{ error.MisusedAggregate, "SELECT DISTINCT id FROM t ORDER BY id, count(*)" },
                // Nothing is left to sort, and this term does not matter.
                .{ null, "SELECT id FROM t ORDER BY id, max(id)" },
                .{ error.MisusedAggregate, "SELECT count(*) FROM t ORDER BY sum(count(*))" },
                .{ error.MisusedAggregate, "SELECT 1 LIMIT count(*)" },
                .{ error.MisusedAlias, "SELECT count(*) AS n FROM t ORDER BY sum(n)" },
                .{ error.MisusedAlias, "SELECT count(*) AS n FROM t WHERE n" },
                .{ error.WrongArgumentCount, "SELECT max()" },
                .{ error.WrongArgumentCount, "SELECT min(*) FROM t" },
                .{ error.WrongArgumentCount, "SELECT sum() FROM t" },
                .{ error.WrongArgumentCount, "SELECT avg(*) FROM t" },
                .{ error.WrongArgumentCount, "SELECT total(1, 2) FROM t" },
                .{ error.WrongArgumentCount, "SELECT count(1, 2) FROM t" },
                .{ error.WrongArgumentCount, "SELECT count(DISTINCT id, x) FROM t" },
                .{ error.WrongArgumentCount, "SELECT 1 FROM t WHERE sum()" },
                .{ error.UnknownFunction, "SELECT sum(nope(1)) FROM t" },
                .{ error.UnknownColumn, "SELECT count(nope) FROM t" },
                .{ error.HexTooBig, "SELECT 1 OR sum(" ++ too_big ++ ") FROM empty" },
                .{ error.HexTooBig, "SELECT count(*) FROM t ORDER BY sum(" ++ too_big ++ ")" },
                .{ null, "SELECT count(*) FROM t ORDER BY " ++ too_big },
                .{ error.UnknownCollation, "SELECT max(x COLLATE nope) FROM t" },
                .{ error.UnknownCollation, "SELECT count(DISTINCT x COLLATE nope) FROM t" },
                .{ error.UnknownCollation, "SELECT DISTINCT count(*) COLLATE nope FROM t" },
                .{ error.UnknownCollation, "SELECT count(*) FROM t ORDER BY x COLLATE nope" },
                .{ error.OutOfRange, "SELECT count(*) FROM t ORDER BY 2" },
                .{ error.DatatypeMismatch, "SELECT count(*) FROM t LIMIT 'x'" },
                // With only the smallest or largest rowid, the row 3 is not always read.
                .{ null, "SELECT max(id) FROM third WHERE abs(a)" },
                .{ null, "SELECT min(id) FROM third WHERE abs(a)" },
                .{ null, "SELECT max(DISTINCT id COLLATE nocase) FROM third WHERE abs(a) ORDER BY a" },
                .{ null, "SELECT max(id), max(id) + 1 FROM third WHERE abs(a) AND id > 1" },
                .{ null, "SELECT max(id) FROM third WHERE abs(a) AND id < 3" },
                .{ null, "SELECT max(id) FROM third WHERE abs(a) AND (id = 1 OR id > 2)" },
                .{ error.IntegerOverflow, "SELECT max(id) FROM third WHERE abs(a) AND id < 4" },
                .{ error.IntegerOverflow, "SELECT max(id), min(id) FROM third WHERE abs(a)" },
                .{ error.IntegerOverflow, "SELECT max(+id) FROM third WHERE abs(a)" },
                .{ error.IntegerOverflow, "SELECT max(5) FROM third WHERE abs(a)" },
                .{ error.IntegerOverflow, "SELECT max(a) FROM third WHERE abs(a)" },
                .{ error.IntegerOverflow, "SELECT max(id) FROM third WHERE abs(a) ORDER BY count(*)" },
                .{ error.IntegerOverflow, "SELECT max(id) FROM third WHERE abs(a) AND id IN (3, 5)" },
                .{ error.IntegerOverflow, "SELECT min(id) FROM third WHERE abs(a) AND (id = 1 OR id = 3)" },
                .{ error.IntegerOverflow, "SELECT max(id) FROM empty WHERE id < " ++ failing },
                .{ null, "SELECT max(id) FROM empty WHERE id > " ++ failing },
                .{ null, "SELECT min(id) FROM empty WHERE id < " ++ failing },
                .{ null, "SELECT max(id), count(*) FROM empty WHERE id < " ++ failing },
            };
            var list: [cases.len]statements.Statement = undefined;
            for (&list, cases) |*statement, case| statement.* = .{
                .sql = case[1],
                // Around a statement with rows, there is more SQL, and in that sqlite3 drops an `ORDER BY`. One that is refused has no rows.
                .columns = if (case[0] != null) 0 else 1 + @as(usize, @intFromBool(std.mem.find(u8, case[1], "), ") != null)),
            };
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}", .{log.written()});
            const answers = try statements.run(arena, space, sqlite3, "known.db", &list, &log.writer);
            for (cases, answers) |case, expected| {
                const outcome = try answer(arena, opened.db, case[1]);
                errdefer std.debug.print("sql: {s}\nsqlite3: {any} {?s}\nazito: {any}\n", .{ case[1], expected.rows, expected.refusal, outcome });
                try testing.expectEqual(case[0], outcome.refusal);
                try query_tests.expectSameOrder(arena, expected.rows, expected.refusal, outcome);
            }
            // sqlite3 has a message of its own for this one.
            const without_argument = "SELECT count(DISTINCT) FROM t";
            try testing.expectError(error.WrongArgumentCount, opened.db.query(without_argument));
            const refused = try statements.run(arena, space, sqlite3, "known.db", &.{.{ .sql = without_argument, .columns = 1 }}, &log.writer);
            try testing.expect(std.mem.find(u8, refused[0].refusal.?, "DISTINCT aggregates must have exactly one argument") != null);
        }
    }.run);
}

/// Values whose sums are hard to get right.
const pools = [_][]const Value{
    &.{ .{ .integer = 1 }, .{ .integer = -7 }, .{ .integer = 4503599627370496 }, .{ .integer = -9007199254740993 }, .{ .integer = 1 << 61 }, .{ .integer = std.math.maxInt(i64) }, .{ .integer = std.math.minInt(i64) } },
    &.{ .{ .real = 0.1 }, .{ .real = 1e16 }, .{ .real = -1e16 }, .{ .real = 1e100 }, .{ .real = -1e100 }, .{ .real = 3.3e-5 }, .{ .real = -0.0 }, .{ .integer = 9007199254740993 }, .{ .integer = 3 } },
    &.{ .{ .text = "12" }, .{ .text = " 3 " }, .{ .text = "0.1" }, .{ .text = "2x" }, .{ .text = "abc" }, .{ .text = "" }, .{ .text = "-0" }, .{ .text = "9223372036854775807" }, .{ .text = "1e2" }, .{ .blob = "5" }, .{ .blob = "" }, .{ .integer = 1 }, .null },
    &.{ .{ .real = 1e308 }, .{ .real = -1e308 }, .{ .real = std.math.inf(f64) }, .{ .real = -std.math.inf(f64) }, .{ .integer = std.math.maxInt(i64) }, .{ .text = "inf" }, .null },
    &.{ .{ .text = "a" }, .{ .text = "A" }, .{ .text = "a " }, .{ .text = "B" }, .{ .blob = "a" }, .{ .real = 1 }, .{ .integer = 1 }, .null, .null },
};

test "aggregate: the functions of random values have the answers of sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions add real numbers in another way.
            if (is_old) return;
            const row_count = 12;
            var setup: Io.Writer.Allocating = .init(arena);
            try setup.writer.writeAll("CREATE TABLE t(id INTEGER PRIMARY KEY, seed INT, v);\nBEGIN;\n");
            for (0..seeds.count) |seed| {
                var prng: std.Random.DefaultPrng = .init(seed);
                const random = prng.random();
                const pool = pools[seed % pools.len];
                for (0..1 + random.uintLessThan(usize, row_count)) |i| {
                    try setup.writer.print("INSERT INTO t VALUES ({d}, {d}, ", .{ seed * row_count + i, seed });
                    try writeValue(&setup.writer, pool[random.uintLessThan(usize, pool.len)]);
                    try setup.writer.writeAll(");\n");
                }
            }
            try setup.writer.writeAll("COMMIT;\n");
            try query_tests.create(arena, space, sqlite3, "random.db", setup.written());
            var opened: Opened = undefined;
            try opened.init(space, "random.db");
            defer opened.deinit();

            var sources: std.ArrayList([]const u8) = .empty;
            var refused: usize = 0;
            for (0..seeds.count) |seed| {
                for ([_][]const u8{ "count", "sum", "total", "avg", "min", "max" }) |function| for ([_][]const u8{ "v", "DISTINCT v", "v COLLATE nocase", "DISTINCT v COLLATE rtrim" }) |argument| {
                    const sql = try std.fmt.allocPrint(arena, "SELECT {s}({s}), id, v FROM t WHERE seed = {d}", .{ function, argument, seed });
                    if ((try answer(arena, opened.db, sql)).refusal != null) refused += 1;
                    try sources.append(arena, sql);
                };
            }
            const answered = try query_tests.compare(arena, space, sqlite3, "random.db", opened.db, sources.items, .same);
            try testing.expectEqual(sources.items.len, answered + refused);
            // The comparison means little if no sum is refused, or most of them.
            try testing.expect(refused > 5 and answered > 10 * refused);
        }
    }.run);
}

const joined_tables =
    \\CREATE TABLE t(id INTEGER PRIMARY KEY, i, c TEXT COLLATE NOCASE, r REAL, s);
    \\INSERT INTO t VALUES (1, 10, 'a', 1, ', '), (2, 1, 'A', 1e300, '-'), (3, NULL, 'b', NULL, 'never'), (4, 2, 'c', -0.5, NULL), (5, 'x', 'C', 1, x'41ff'), (6, NULL, NULL, 9e999, '');
    \\CREATE TABLE k(v, a TEXT, b INT, PRIMARY KEY(b, a)) WITHOUT ROWID;
    \\INSERT INTO k VALUES (1, 'x', 2), ('two', 'y', 1), (1.0, 'z', 1), ('Two', 'w', 3);
    \\CREATE TABLE odd(a);
    \\INSERT INTO odd VALUES (x''), (''), (x'00'), (char(0) || 'é'), (x'ff'), (NULL), (''), (9223372036854775807), (0.1);
    \\CREATE TABLE empty(a, id INTEGER PRIMARY KEY);
;

test "aggregate: group_concat and DISTINCT have the answers of sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions write some real numbers in another way.
            if (is_old) return;
            try query_tests.create(arena, space, sqlite3, "joined.db", joined_tables);
            var opened: Opened = undefined;
            try opened.init(space, "joined.db");
            defer opened.deinit();
            const one: statements.Value = .{ .integer = 1 };
            const three: statements.Value = .{ .integer = 3 };
            const known = [_]struct { []const u8, []const statements.Value }{
                .{ "SELECT group_concat(i) FROM t", &.{.{ .text = "10,1,2,x" }} },
                .{ "SELECT group_concat(i, '-') FROM t", &.{.{ .text = "10-1-2-x" }} },
                .{ "SELECT count(DISTINCT c), count(DISTINCT c COLLATE binary) FROM t", &.{ three, .{ .integer = 5 } } },
                .{ "SELECT group_concat(DISTINCT c) FROM t", &.{.{ .text = "a,b,c" }} },
                .{ "SELECT group_concat(DISTINCT v), group_concat(DISTINCT v COLLATE nocase) FROM k NOT INDEXED", &.{ .{ .text = "two,1.0,Two" }, .{ .text = "two,1.0" } } },
                // The separator is that of the row whose value comes after it.
                .{ "SELECT group_concat(id, s) FROM t WHERE id < 5", &.{.{ .text = "1-2never34" }} },
                .{ "SELECT group_concat(i, id) FROM t", &.{.{ .text = "1021425x" }} },
                .{ "SELECT group_concat(r) FROM t", &.{.{ .text = "1.0,1.0e+300,-0.5,1.0,Inf" }} },
                .{ "SELECT group_concat(a), group_concat(NULL) FROM empty", &.{ .null, .null } },
                .{ "SELECT group_concat(''), group_concat(x'')", &.{ .{ .text = "" }, .{ .text = "" } } },
                .{ "SELECT length(DISTINCT 1)", &.{one} },
                .{ "SELECT max(DISTINCT 1, 3), length(DISTINCT 'ab')", &.{ three, .{ .integer = 2 } } },
            };
            var sources: std.ArrayList([]const u8) = .empty;
            for (known) |case| {
                errdefer std.debug.print("sql: {s}\n", .{case[0]});
                const outcome = try answer(arena, opened.db, case[0]);
                try testing.expectEqual(null, outcome.refusal);
                try testing.expectEqualDeep(&[_][]const statements.Value{case[1]}, outcome.rows);
                try sources.append(arena, case[0]);
            }
            try sources.appendSlice(arena, &.{
                "SELECT group_concat(a), typeof(group_concat(a)), length(group_concat(a)) FROM odd",
                "SELECT group_concat(DISTINCT a), group_concat(a, a), group_concat(a, x'00') FROM odd",
                "SELECT group_concat(id, s), group_concat(s, id), group_concat(id, NULL), group_concat(id, 1.5), group_concat(id, '') FROM t",
                "SELECT GROUP_CONCAT(ALL i), group_concat(i), group_concat(i, ','), group_concat(id, 'x') || group_concat(id, 'X') FROM t",
                "SELECT id, group_concat(i) FROM t",
                "SELECT id, group_concat(i), max(r), group_concat(DISTINCT r) FROM t",
                "SELECT id, min(i), group_concat(DISTINCT c), sum(DISTINCT i) FROM t",
                "SELECT group_concat(id) || '!', length(group_concat(i)), group_concat(id) + 1, group_concat(id) = 123456 FROM t",
                "SELECT group_concat(id) FROM t WHERE id > 2 AND i IS NULL",
                "SELECT group_concat(id) FROM t WHERE 0",
                "SELECT group_concat(id) FROM t LIMIT 0",
                "SELECT count(*) FROM t HAVING group_concat(i) = '10,1,2,x' ORDER BY group_concat(DISTINCT i)",
                "SELECT c, group_concat(id), group_concat(DISTINCT c), count(DISTINCT r) FROM t GROUP BY c",
                "SELECT c, group_concat(DISTINCT r) AS z FROM t GROUP BY c HAVING z IS NOT NULL ORDER BY z DESC, c",
                "SELECT b, group_concat(a), group_concat(DISTINCT v), total(DISTINCT b) FROM k GROUP BY b",
                "SELECT id, group_concat(i, s) FROM t GROUP BY id",
                "SELECT group_concat(a, id) FROM empty GROUP BY a",
                "SELECT DISTINCT group_concat(typeof(i)) FROM t GROUP BY id",
                // The first COLLATE in the arguments counts, but not the one of a column.
                "SELECT group_concat(c) = 'A,A,B,C,C', group_concat(c, ',' COLLATE nocase) = 'A,A,B,C,C' FROM t",
                "SELECT group_concat(c COLLATE binary, ',' COLLATE nocase) = 'A,A,B,C,C', group_concat(c COLLATE nocase, ',' COLLATE binary) = 'A,A,B,C,C' FROM t",
                "SELECT group_concat(c COLLATE nope) FROM t",
                "SELECT abs(DISTINCT -3), coalesce(DISTINCT NULL, 2), upper(DISTINCT c), nullif(DISTINCT 1, 1) FROM t",
                "SELECT id FROM t WHERE length(DISTINCT i) = 2 OR i IN (length(DISTINCT 'a'))",
            });
            for (sources.items) |sql| {
                errdefer std.debug.print("sql: {s}\n", .{sql});
                try testing.expectEqual(null, (try answer(arena, opened.db, sql)).refusal);
            }
            _ = try query_tests.compare(arena, space, sqlite3, "joined.db", opened.db, sources.items, .same);
        }
    }.run);
}

test "aggregate: a DISTINCT without exactly one argument is refused where sqlite3 does it" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions compute some parts at other times.
            if (is_old) return;
            try query_tests.create(arena, space, sqlite3, "joined.db", joined_tables);
            var opened: Opened = undefined;
            try opened.init(space, "joined.db");
            defer opened.deinit();
            const one_argument = "DISTINCT aggregates must have exactly one argument";
            const failing = "abs(-9223372036854775808)";
            const cases = [_]struct { query_tests.Error, []const u8, []const u8 }{
                .{ error.WrongArgumentCount, one_argument, "SELECT count(DISTINCT) FROM t" },
                .{ error.WrongArgumentCount, one_argument, "SELECT count(DISTINCT)" },
                .{ error.WrongArgumentCount, one_argument, "SELECT group_concat(DISTINCT i, '-') FROM t" },
                .{ error.WrongArgumentCount, one_argument, "SELECT group_concat(DISTINCT a, ',') FROM empty" },
                .{ error.WrongArgumentCount, one_argument, "SELECT 0 AND group_concat(DISTINCT i, s) FROM t LIMIT 0" },
                .{ error.WrongArgumentCount, one_argument, "SELECT count(*) FROM t WHERE 0 ORDER BY group_concat(DISTINCT i, 1)" },
                .{ error.WrongArgumentCount, one_argument, "SELECT c FROM t GROUP BY c HAVING 0 AND count(DISTINCT)" },
                .{ error.WrongArgumentCount, one_argument, "SELECT c FROM t GROUP BY c ORDER BY group_concat(DISTINCT i, 1)" },
                .{ error.WrongArgumentCount, "wrong number of arguments to function count()", "SELECT count(DISTINCT id, i) FROM t" },
                .{ error.WrongArgumentCount, "wrong number of arguments to function group_concat()", "SELECT group_concat(DISTINCT) FROM t" },
                .{ error.WrongArgumentCount, "wrong number of arguments to function group_concat()", "SELECT group_concat() FROM t" },
                .{ error.WrongArgumentCount, "wrong number of arguments to function group_concat()", "SELECT group_concat(*) FROM t" },
                .{ error.WrongArgumentCount, "wrong number of arguments to function group_concat()", "SELECT group_concat(1, 2, 3) FROM t" },
                .{ error.WrongArgumentCount, "wrong number of arguments to function length()", "SELECT length(DISTINCT)" },
                .{ error.WrongArgumentCount, "wrong number of arguments to function abs()", "SELECT abs(DISTINCT 1, 2)" },
                // Before it looks at the arguments, sqlite3 looks for all names, and whether there can be such a function.
                .{ error.UnknownFunction, "no such function: nope", "SELECT count(DISTINCT), nope() FROM t" },
                .{ error.UnknownFunction, "no such function: nope", "SELECT nope(DISTINCT 1)" },
                .{ error.UnknownColumn, "no such column: nope", "SELECT group_concat(DISTINCT i, 1), nope FROM t" },
                .{ error.MisusedAggregate, "misuse of aggregate", "SELECT count(*) FROM t WHERE count(DISTINCT)" },
                .{ error.MisusedAggregate, "misuse of aggregate", "SELECT id FROM t WHERE group_concat(i)" },
                .{ error.MisusedAggregate, "misuse of aggregate", "SELECT id FROM t ORDER BY group_concat(DISTINCT i, 1)" },
                .{ error.MisusedAggregate, "misuse of aggregate", "SELECT sum(group_concat(DISTINCT i, 1)) FROM t" },
                .{ error.MisusedAggregate, "misuse of aggregate", "SELECT group_concat(i, max(s)) FROM t" },
                .{ error.HexTooBig, "hex literal too big", "SELECT 0 AND group_concat(i, 0x10000000000000000) FROM t" },
                .{ error.UnknownCollation, "no such collation sequence: nope", "SELECT group_concat(DISTINCT i COLLATE nope) FROM t" },
                // The separator is computed for every row, even for one whose value does not count.
                .{ error.IntegerOverflow, "integer overflow", "SELECT group_concat(NULL, " ++ failing ++ ")" },
                .{ error.IntegerOverflow, "integer overflow", "SELECT 0 AND group_concat(i, abs(-9223372036854775807 - id)) FROM t" },
            };
            var list: [cases.len]statements.Statement = undefined;
            for (&list, cases) |*statement, case| statement.* = .{ .sql = case[2], .columns = 0 };
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}", .{log.written()});
            const answers = try statements.run(arena, space, sqlite3, "joined.db", &list, &log.writer);
            for (cases, answers) |case, expected| {
                const err, const reason, const sql = case;
                const outcome = try answer(arena, opened.db, sql);
                errdefer std.debug.print("sql: {s}\nsqlite3: {?s}\nazito: {any}\n", .{ sql, expected.refusal, outcome });
                try testing.expectEqual(err, outcome.refusal orelse return error.NotRefused);
                try query_tests.expectReason(err, expected.refusal);
                try testing.expect(std.mem.find(u8, expected.refusal.?, reason) != null);
            }
            // sqlite3 answers these, but azito does not yet.
            const sources = [_][]const u8{
                "SELECT group_concat(i ORDER BY id DESC) FROM t",      "SELECT group_concat(i, '-' ORDER BY s, id) FROM t", "SELECT group_concat(DISTINCT i ORDER BY i) FROM t",
                "SELECT group_concat(i) FILTER (WHERE id > 2) FROM t", "SELECT count(DISTINCT c) FILTER (WHERE i) FROM t",
            };
            for (sources) |sql| try testing.expectError(error.Unsupported, opened.db.query(sql));
            _ = try query_tests.compare(arena, space, sqlite3, "joined.db", opened.db, &sources, .same);
        }
    }.run);
}
