//! Tests of the tool that runs a list of statements in one sqlite3 process.

const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const fake_sqlite3 = @import("fake.zig");
const oracle = @import("sqlite3.zig");
const statements = @import("statements.zig");
const Statement = statements.Statement;
const Value = statements.Value;
const Workspace = @import("workspace.zig").Workspace;

/// A statement, and the answer that it must get.
const Case = struct {
    sql: []const u8,
    columns: usize = 1,
    rows: []const []const Value = &.{},
    /// A part of the message, or null if the statement must not be refused.
    refusal: ?[]const u8 = null,
};

/// Runs all of `cases` in one list and checks each answer.
fn expectAnswers(space: Workspace, sqlite3: oracle.Sqlite3, cases: []const Case) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var log: Io.Writer.Allocating = .init(arena);
    errdefer std.debug.print("{s}", .{log.written()});

    const list = try arena.alloc(Statement, cases.len);
    for (list, cases) |*statement, case| statement.* = .{ .sql = case.sql, .columns = case.columns };
    const answers = try statements.run(arena, space, sqlite3, ":memory:", list, &log.writer);
    try testing.expectEqual(cases.len, answers.len);
    for (cases, answers) |case, answer| {
        errdefer std.debug.print("statement: {s}\nrefusal: {?s}\n", .{ case.sql, answer.refusal });
        try testing.expectEqualDeep(case.rows, answer.rows);
        try testing.expectEqual(case.refusal != null, answer.refusal != null);
        if (case.refusal) |part| try testing.expect(std.mem.find(u8, answer.refusal.?, part) != null);
    }
}

/// Checks that `list` ends with `expected` instead of answers, and that the log says something.
fn expectFailure(space: Workspace, sqlite3: oracle.Sqlite3, expected: anyerror, list: []const Statement) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var log: Io.Writer.Allocating = .init(arena_state.allocator());
    errdefer std.debug.print("statement: {s}\n{s}", .{ list[0].sql, log.written() });
    try testing.expectError(expected, statements.run(arena_state.allocator(), space, sqlite3, ":memory:", list, &log.writer));
    try testing.expect(log.written().len > 0);
}

fn integers(comptime values: []const i64) []const []const Value {
    comptime var rows: []const []const Value = &.{};
    inline for (values) |value| rows = rows ++ .{@as([]const Value, &.{.{ .integer = value }})};
    return rows;
}

fn real(value: f64) Value {
    return .{ .real = @bitCast(value) };
}

const create_t = "CREATE TABLE t(id); INSERT INTO t VALUES (1), (2), (3), (5), (-4)";

test "statements: answers, refusals and refusals after rows are kept apart" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            try expectAnswers(space, sqlite3, &.{
                .{ .sql = create_t, .columns = 0 },
                .{ .sql = "SELECT nope FROM t", .refusal = "no such column: nope" },
                .{ .sql = "SELECT '#1'", .rows = &.{&.{.{ .text = "#1" }}} },
                .{
                    .sql = "SELECT abs(CASE WHEN id=3 THEN -9223372036854775807-1 ELSE id END) FROM t LIMIT 5",
                    .rows = integers(&.{ 1, 2 }),
                    .refusal = "integer overflow",
                },
                .{ .sql = "SELECT id FROM t WHERE id > 9" },
                .{ .sql = "SELECT id, 'x' FROM t WHERE id < 2", .columns = 2, .rows = &.{
                    &.{ .{ .integer = 1 }, .{ .text = "x" } },
                    &.{ .{ .integer = -4 }, .{ .text = "x" } },
                } },
                .{ .sql = "INSERT INTO absent VALUES (1)", .columns = 0, .refusal = "no such table: absent" },
                .{ .sql = "INSERT INTO t VALUES (6)", .columns = 0 },
                .{ .sql = "SELECT count(*) FROM t", .rows = integers(&.{6}) },
            });
        }
    }.run);
}

test "statements: every type keeps its value" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            const long: [100_000]u8 = @splat(0);
            try expectAnswers(space, sqlite3, &.{
                .{ .sql = "SELECT NULL, 1, 1.0, '1', x'31'", .columns = 5, .rows = &.{
                    &.{ .null, .{ .integer = 1 }, real(1.0), .{ .text = "1" }, .{ .blob = "1" } },
                } },
                .{ .sql = "VALUES (9223372036854775807), (-9223372036854775807 - 1)", .rows = integers(&.{ std.math.maxInt(i64), std.math.minInt(i64) }) },
                .{ .sql = "SELECT 0.1 + 0.2, 0.3, 5e-324, 9e999, -9e999", .columns = 5, .rows = &.{
                    &.{ .{ .real = 0x3FD3333333333334 }, .{ .real = 0x3FD3333333333333 }, .{ .real = 1 }, real(std.math.inf(f64)), real(-std.math.inf(f64)) },
                } },
                .{ .sql = "SELECT 0.0, ieee754_from_blob(x'8000000000000000')", .columns = 2, .rows = &.{
                    &.{ .{ .real = 0 }, .{ .real = 0x8000000000000000 } },
                } },
                .{ .sql = "SELECT 'a' || char(0) || 'b', 'a|b' || char(10) || 'あ', ''", .columns = 3, .rows = &.{
                    &.{ .{ .text = "a\x00b" }, .{ .text = "a|b\nあ" }, .{ .text = "" } },
                } },
                .{ .sql = "SELECT x'00ff7c0a', x'', zeroblob(100000)", .columns = 3, .rows = &.{
                    &.{ .{ .blob = "\x00\xff|\n" }, .{ .blob = "" }, .{ .blob = &long } },
                } },
            });
        }
    }.run);
}

test "statements: 200 statements start sqlite3 only once" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const counting = try fake_sqlite3.create(arena, space, sqlite3, "echo start >> starts");
            var cases: [200]Case = undefined;
            for (&cases, 0..) |*case, i| {
                const rows = try arena.dupe([]const Value, &.{try arena.dupe(Value, &.{.{ .integer = @intCast(i) }})});
                case.* = if (i % 3 == 0)
                    .{ .sql = try std.fmt.allocPrint(arena, "SELECT nope{d}", .{i}), .refusal = try std.fmt.allocPrint(arena, "no such column: nope{d}", .{i}) }
                else
                    .{ .sql = try std.fmt.allocPrint(arena, "SELECT {d}", .{i}), .rows = rows };
            }
            try expectAnswers(space, counting, &cases);
            try testing.expectEqualStrings("start\n", try space.dir.readFileAlloc(space.io, "starts", arena, .unlimited));
        }
    }.run);
}

test "statements: rows come out as they do without the SQL around the query" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            try expectAnswers(space, sqlite3, &.{
                .{ .sql = create_t, .columns = 0 },
                .{ .sql = "SELECT id FROM t ORDER BY abs(id) DESC", .rows = integers(&.{ 5, -4, 3, 2, 1 }) },
                .{ .sql = "SELECT 1 UNION ALL SELECT 3 UNION ALL SELECT 2 ORDER BY 1 DESC", .rows = integers(&.{ 3, 2, 1 }) },
                .{ .sql = "SELECT 7 UNION ALL SELECT abs(-9223372036854775807 - 1)", .rows = integers(&.{7}), .refusal = "integer overflow" },
                // Sorting reads every row first, so nothing comes out before the refusal.
                .{ .sql = "SELECT abs(CASE WHEN id=3 THEN -9223372036854775807-1 ELSE id END) FROM t ORDER BY 1", .refusal = "integer overflow" },
                .{ .sql = "WITH u AS (SELECT max(id) AS m FROM t) SELECT m FROM u", .rows = integers(&.{5}) },
                .{ .sql = "/* first */ select 1 -- last", .rows = integers(&.{1}) },
            });
        }
    }.run);
}

test "statements: broken SQL is refused and does not reach the next statement" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            const broken = [_]Case{
                .{ .sql = "SELECT 'open", .refusal = "unrecognized token" },
                .{ .sql = "SELECT \"open", .refusal = "unrecognized token" },
                .{ .sql = "SELECT `open", .refusal = "unrecognized token" },
                .{ .sql = "SELECT [open", .refusal = "unrecognized token" },
                .{ .sql = "INSERT INTO t VALUES ('open", .columns = 0, .refusal = "unrecognized token" },
                .{ .sql = "SELECT (1", .refusal = "" },
                .{ .sql = "SELECT 1)", .refusal = "syntax error" },
                // This would be valid inside the SQL around a query.
                .{ .sql = "SELECT 1), other AS (SELECT 2", .refusal = "syntax error" },
                .{ .sql = "SELECT", .refusal = "" },
                .{ .sql = "SELEC 1", .refusal = "syntax error" },
            };
            var cases: [broken.len * 2]Case = undefined;
            for (broken, 0..) |case, i| {
                cases[i * 2] = case;
                cases[i * 2 + 1] = .{ .sql = "SELECT ';', '(', '--', '/*', 'it''s'", .columns = 5, .rows = &.{
                    &.{ .{ .text = ";" }, .{ .text = "(" }, .{ .text = "--" }, .{ .text = "/*" }, .{ .text = "it's" } },
                } };
            }
            try expectAnswers(space, sqlite3, &cases);
        }
    }.run);
}

test "statements: a statement that cannot be compared is an error, not a refusal" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            const cases = [_]struct { anyerror, Statement }{
                .{ error.WrongColumnCount, .{ .sql = "SELECT 1, 2", .columns = 1 } },
                .{ error.WrongColumnCount, .{ .sql = "SELECT 1", .columns = 2 } },
                .{ error.UnexpectedOutput, .{ .sql = "SELECT 1", .columns = 0 } },
                .{ error.UnexpectedOutput, .{ .sql = "SELECT ''", .columns = 0 } },
                .{ error.UnexpectedOutput, .{ .sql = "PRAGMA user_version", .columns = 1 } },
                .{ error.SemicolonInQuery, .{ .sql = "SELECT 1;", .columns = 1 } },
                .{ error.OpenComment, .{ .sql = "SELECT 1 /* open", .columns = 1 } },
                .{ error.NulInSql, .{ .sql = "SELECT 'a\x00b'", .columns = 1 } },
                .{ error.CrlfInSql, .{ .sql = "SELECT 'a\r\nb'", .columns = 1 } },
                .{ error.DotCommandInSql, .{ .sql = "-- comment\n.quit", .columns = 0 } },
                // sqlite3 waits for the END of the trigger, so it takes in the marks.
                .{ error.MissingMark, .{ .sql = "CREATE TRIGGER r INSERT ON t BEGIN SELECT 1", .columns = 0 } },
            };
            for (cases) |case| try expectFailure(space, sqlite3, case[0], &.{ case[1], .{ .sql = "SELECT 1", .columns = 1 } });
        }
    }.run);
}

test "statements: a line that can end a statement is an error, not a refusal" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            for ([_]Statement{
                .{ .sql = "SELECT 4\n/\n2", .columns = 1 },
                .{ .sql = "SELECT 4 -- comment\n \t/ \n2", .columns = 1 },
                .{ .sql = "SELECT 1 AS\ngo", .columns = 1 },
                .{ .sql = "SELECT 1 AS\n Go \n", .columns = 1 },
                .{ .sql = "INSERT INTO t VALUES (4\n/\n2)", .columns = 0 },
                .{ .sql = "go\n", .columns = 0 },
                // This one would be in a file of its own.
                .{ .sql = "SELECT 4\n/\n'open", .columns = 1 },
            }) |statement| try expectFailure(space, sqlite3, error.TerminatorLineInSql, &.{statement});
            // Inside a quote or a comment, or with anything else on it, the line is only a part of the statement.
            try expectAnswers(space, sqlite3, &.{
                .{ .sql = "SELECT 'a\n/\ngo\n'", .rows = &.{&.{.{ .text = "a\n/\ngo\n" }}} },
                .{ .sql = "SELECT 1 /*\n/\ngo\n*/", .rows = integers(&.{1}) },
                .{ .sql = "SELECT 4\n/ 2 AS\ngone", .rows = integers(&.{2}) },
            });
        }
    }.run);
}

test "statements: a write after WITH is not refused because of the SQL around a query" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            const with = "WITH u(a) AS (SELECT 1), v AS MATERIALIZED (SELECT 2) ";
            for ([_][]const u8{
                "WITH u AS (SELECT 1) INSERT INTO t SELECT 1 RETURNING id",
                with ++ "INSERT INTO t SELECT 1 RETURNING id",
                with ++ "REPLACE INTO t SELECT 1 RETURNING id",
                with ++ "UPDATE t SET id = 1 RETURNING id",
                with ++ "/* comment */ delete FROM t RETURNING id",
                // This row looks like a value in the form of `dump.writeValueSql`.
                "INSERT INTO t VALUES (1) RETURNING 'null'",
            }) |sql| {
                try expectFailure(space, sqlite3, error.UnexpectedOutput, &.{ .{ .sql = create_t, .columns = 0 }, .{ .sql = sql, .columns = 1 } });
            }
            // Without rows, the write is run and has an answer.
            try expectAnswers(space, sqlite3, &.{
                .{ .sql = create_t, .columns = 0 },
                .{ .sql = with ++ "INSERT INTO t SELECT a FROM u", .columns = 0 },
                .{ .sql = with ++ "SELECT count(*) FROM t", .rows = integers(&.{6}) },
                .{ .sql = with ++ "VALUES (3)", .rows = integers(&.{3}) },
                .{ .sql = "WITH RECURSIVE replace(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM replace WHERE x < 3) SELECT x FROM replace", .rows = integers(&.{ 1, 2, 3 }) },
                .{ .sql = "WITH u AS (SELECT 1)", .refusal = "" },
                .{ .sql = "WITH u AS (SELECT 1) SELEC 1", .refusal = "syntax error" },
            });
        }
    }.run);
}

test "statements: a sqlite3 that fails gives no answers" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const cases = [_]struct { anyerror, []const u8 }{
                .{ error.MissingMark, "exit 0" },
                .{ error.MissingMark, "kill -s KILL $$" },
                // Answers everything, but ends with a failure that belongs to no statement.
                .{ error.Sqlite3Failed, "\"$REAL\" \"$@\"; exit 1" },
                .{ error.Sqlite3Failed, "\"$REAL\" \"$@\"; echo more; exit 0" },
                .{ error.UnexpectedOutput, "echo real:1" },
            };
            for (cases) |case| {
                const fake = try fake_sqlite3.create(arena, space, sqlite3, case[1]);
                try expectFailure(space, fake, case[0], &.{.{ .sql = "SELECT 1", .columns = 1 }});
            }
        }
    }.run);
}

test "statements: the values of variables are those of one statement only" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}", .{log.written()});
            const sql = "SELECT ?, :a";
            const answers = try statements.run(arena, space, sqlite3, ":memory:", &.{
                .{ .sql = sql, .columns = 2 },
                .{ .sql = sql, .columns = 2, .parameters = &.{ .{ .name = "?1", .value = .{ .text = "it's\r\n\x00" } }, .{ .name = ":a", .value = .{ .real = 0.1 } } } },
                .{ .sql = sql, .columns = 2, .parameters = &.{.{ .name = ":a", .value = .{ .blob = "\xff" } }} },
                .{ .sql = "SELECT nope", .columns = 1, .parameters = &.{.{ .name = "?1", .value = .null }} },
                .{ .sql = sql, .columns = 2 },
            }, &log.writer);
            const none: []const Value = &.{ .null, .null };
            for ([_]?[]const Value{ none, &.{ .{ .text = "it's\r\n\x00" }, real(0.1) }, &.{ .null, .{ .blob = "\xff" } }, null, none }, answers) |expected, answer| {
                try testing.expectEqual(expected == null, answer.refusal != null);
                try testing.expectEqualDeep(if (expected) |row| @as([]const []const Value, &.{row}) else &.{}, answer.rows);
            }
        }
    }.run);
}
