//! Tests that compare how `azito.sql_expression` reads an expression with how the real sqlite3 does.
//!
//! sqlite3 cannot be asked for its tree. Instead, it computes both the source and the text that azito writes from its
//! tree. In that text the parentheses say how everything groups, so a tree that groups in another way gives another value.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;
const azito = @import("azito");
const oracle = @import("sqlite3.zig");
const seeds = @import("seeds.zig");
const statements = @import("statements.zig");
const Workspace = @import("workspace.zig").Workspace;
const sql_expression = azito.sql_expression;

/// How many times each kind of result came up.
const Seen = struct {
    /// Both texts gave the same value.
    values: usize = 0,
    /// Both texts were refused for the same reason when they ran.
    refused: usize = 0,
    /// sqlite3 and azito both found that the source does not follow the grammar.
    unreadable: usize = 0,
    /// azito does not read it yet, so nothing was compared.
    unsupported: usize = 0,
};

/// The SQL around each expression.
const Frame = struct {
    before: []const u8 = "SELECT ",
    after: []const u8 = "",

    /// Here, a word after the expression cannot be taken as the name of the column, nor a comma as the start of another one.
    const closed: Frame = .{ .before = "SELECT (CASE WHEN 0 THEN 0 ELSE ", .after = " END)" };
};

/// Compares every one of `sources`. `setup` runs first.
fn compare(
    arena: Allocator,
    space: Workspace,
    sqlite3: oracle.Sqlite3,
    setup: []const []const u8,
    frame: Frame,
    sources: []const []const u8,
    seen: *Seen,
) !void {
    var log: Io.Writer.Allocating = .init(arena);
    errdefer std.debug.print("{s}", .{log.written()});

    var list: std.ArrayList(statements.Statement) = .empty;
    for (setup) |sql| try list.append(arena, .{ .sql = sql, .columns = 0 });
    const written = try arena.alloc(sql_expression.Error![]const u8, sources.len);
    for (sources, written) |source, *text| {
        // Even without a tree to write, there is a second statement, so that the answers stay in pairs.
        text.* = write(arena, source);
        for ([_][]const u8{ source, text.* catch source }) |expression| {
            try list.append(arena, .{ .sql = try std.mem.concat(arena, u8, &.{ frame.before, expression, frame.after }), .columns = 1 });
        }
    }
    const answers = try statements.run(arena, space, sqlite3, ":memory:", list.items, &log.writer);
    for (answers[0..setup.len]) |answer| try testing.expectEqual(null, answer.refusal);

    for (sources, written, 0..) |source, result, i| {
        const answer = answers[setup.len + 2 * i];
        const answer_to_written = answers[setup.len + 2 * i + 1];
        errdefer std.debug.print("source: {s}\nazito: {s}\nsqlite3: {any} {?s}\nafter azito: {any} {?s}\n", .{
            shortened(source),      shortened(result catch |err| @errorName(err)), answer.rows, answer.refusal,
            answer_to_written.rows, answer_to_written.refusal,
        });
        const reason = if (answer.refusal) |message| reasonOf(message) else null;
        if (result) |_| {
            if (reason) |text| {
                try testing.expect(!isAboutGrammar(text));
                try testing.expectEqualStrings(text, reasonOf(answer_to_written.refusal orelse return error.NotRefused));
                seen.refused += 1;
            } else {
                try testing.expectEqual(null, answer_to_written.refusal);
                try testing.expectEqual(1, answer.rows.len);
                seen.values += 1;
            }
            try testing.expectEqualDeep(answer.rows, answer_to_written.rows);
        } else |err| switch (err) {
            error.Syntax, error.Unreadable => {
                try testing.expect(isAboutGrammar(reason orelse return error.NotRefused));
                seen.unreadable += 1;
            },
            error.TooDeep => {
                try testing.expectEqualStrings(too_deep, reason orelse return error.NotRefused);
                seen.refused += 1;
            },
            error.Unsupported => seen.unsupported += 1,
            // No source here has such a number.
            error.OutOfMemory, error.VariableOutOfRange => |e| return e,
        }
    }
}

const too_deep = std.fmt.comptimePrint("Expression tree is too large (maximum depth {d})", .{sql_expression.max_depth});

fn write(arena: Allocator, source: []const u8) sql_expression.Error![]const u8 {
    const expression = try sql_expression.parse(arena, source);
    return std.fmt.allocPrint(arena, "{f}", .{&expression});
}

/// The reason in a message of sqlite3, without the line number before it and the SQL after it.
fn reasonOf(message: []const u8) []const u8 {
    const line = message[0 .. std.mem.findScalar(u8, message, '\n') orelse message.len];
    return (std.mem.cut(u8, line, ": ") orelse return line)[1];
}

fn isAboutGrammar(reason: []const u8) bool {
    for ([_][]const u8{ "syntax error", "unrecognized token", "incomplete input" }) |part| {
        if (std.mem.find(u8, reason, part) != null) return true;
    }
    return false;
}

fn shortened(text: []const u8) []const u8 {
    return text[0..@min(text.len, 1000)];
}

/// Runs `function` with each sqlite3. The last argument tells whether it is older than 3.55, the version azito follows.
fn forEach(comptime function: fn (Allocator, Workspace, oracle.Sqlite3, bool) anyerror!void) !void {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const result = try sqlite3.run(space, ":memory:", &.{"SELECT sqlite_version();"}, .{});
            defer result.deinit(space.gpa);
            const is_old = !try oracle.atLeastVersion(std.mem.trim(u8, result.stdout, "\r\n"), 3, 55);
            try function(arena, space, sqlite3, is_old);
        }
    }.run);
}

test "sql_expression: well-known differences have the answers of sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            const cases = [_]struct { []const u8, statements.Value }{
                .{ "NOT 1 = 2", .{ .integer = 1 } },
                .{ "1 = 2 < 3", .{ .integer = 1 } },
                .{ "-1 || 2", .{ .text = "-12" } },
                .{ "1 + 2 || 3", .{ .integer = 24 } },
                .{ "2 * 3 || 4", .{ .integer = 68 } },
                .{ "- 'a' || 'b'", .{ .text = "0b" } },
                .{ "NOT 0 + 1", .{ .integer = 0 } },
                .{ "\"length\"('a')", .{ .integer = 1 } },
                .{ "2 IS NOT 1 = 0", .{ .integer = 0 } },
                .{ "typeof(-(9223372036854775808))", .{ .text = "integer" } },
            };
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}", .{log.written()});
            var list: [2 * cases.len]statements.Statement = undefined;
            for (cases, 0..) |case, i| {
                for ([_][]const u8{ case[0], try write(arena, case[0]) }, list[2 * i ..][0..2]) |expression, *statement| {
                    statement.* = .{ .sql = try std.mem.concat(arena, u8, &.{ "SELECT ", expression }), .columns = 1 };
                }
            }
            const answers = try statements.run(arena, space, sqlite3, ":memory:", &list, &log.writer);
            for (list, answers, 0..) |statement, answer, i| {
                errdefer std.debug.print("{s}\n{?s}\n", .{ statement.sql, answer.refusal });
                try testing.expectEqualDeep(@as([]const []const statements.Value, &.{&.{cases[i / 2][1]}}), answer.rows);
            }
        }
    }.run);
}

test "sql_expression: IS, BETWEEN, IN, LIKE and CASE have the answers of sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            const cases = [_]struct { []const u8, statements.Value }{
                .{ "1 BETWEEN 0 AND 2 AND 0", .{ .integer = 0 } },
                .{ "2 BETWEEN 1 AND 3 BETWEEN 0 AND 1", .{ .integer = 1 } },
                .{ "1 IN ()", .{ .integer = 0 } },
                .{ "NULL IN ()", .{ .integer = 0 } },
                .{ "1 IN (NULL)", .null },
                .{ "2 NOT IN (1, NULL)", .null },
                .{ "1 NOT NULL", .{ .integer = 1 } },
                .{ "2 IS TRUE", .{ .integer = 1 } },
                .{ "2 = TRUE", .{ .integer = 0 } },
                .{ "NULL NOT IN ()", .{ .integer = 1 } },
                .{ "2 NOT BETWEEN 0 AND 1 = 1", .{ .integer = 1 } },
                .{ "'a_' LIKE 'a!_' ESCAPE '!' IS NOT 0", .{ .integer = 1 } },
                .{ "CASE 2 WHEN 1 THEN 'a' WHEN 2 THEN 'b' ELSE 'c' END", .{ .text = "b" } },
                .{ "CASE WHEN 0 THEN 1 END", .null },
            };
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}", .{log.written()});
            var list: [2 * cases.len]statements.Statement = undefined;
            for (cases, 0..) |case, i| {
                for ([_][]const u8{ case[0], try write(arena, case[0]) }, list[2 * i ..][0..2]) |expression, *statement| {
                    statement.* = .{ .sql = try std.mem.concat(arena, u8, &.{ "SELECT ", expression }), .columns = 1 };
                }
            }
            const answers = try statements.run(arena, space, sqlite3, ":memory:", &list, &log.writer);
            for (list, answers, 0..) |statement, answer, i| {
                errdefer std.debug.print("{s}\n{?s}\n", .{ statement.sql, answer.refusal });
                try testing.expectEqualDeep(@as([]const []const statements.Value, &.{&.{cases[i / 2][1]}}), answer.rows);
            }
        }
    }.run);
}

test "sql_expression: sqlite3 refuses MATCH too" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}", .{log.written()});
            for ([_][]const u8{ "'a' MATCH 'a'", "'a' NOT MATCH 'a'" }) |source| {
                try testing.expectError(error.Unsupported, write(arena, source));
                const sql = try std.mem.concat(arena, u8, &.{ "SELECT ", source });
                const answers = try statements.run(arena, space, sqlite3, ":memory:", &.{.{ .sql = sql, .columns = 1 }}, &log.writer);
                const refusal = answers[0].refusal orelse return error.NotRefused;
                try testing.expectEqualStrings("unable to use function MATCH in the requested context", reasonOf(refusal));
            }
        }
    }.run);
}

test "sql_expression: BETWEEN, IN and CASE follow the grammar of sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            var seen: Seen = .{};
            try compare(arena, space, sqlite3, &.{}, .closed, &.{
                "1 BETWEEN NOT 0 AND 1",             "1 BETWEEN 2 AND NOT 3 = 4 AND 5", "1 BETWEEN 2 = 3 AND 4",                        "1 LIKE NOT 2 BETWEEN 3 AND 4 ESCAPE '5'",
                "1 BETWEEN 0 BETWEEN 0 AND 4 AND 5", "2 IS (NOT 1 IN ())",              "1 BETWEEN CASE WHEN 2 AND 0 THEN 4 END AND 5", "'a' IN ('A' COLLATE nocase)",
                "'a' COLLATE nocase IN ('A')",       "1 IN ('1')",                      "'a' IN ('A' COLLATE nocase, 'b')",             "CASE 'a' WHEN 'A' COLLATE nocase THEN 1 END",
            }, &seen);
            try testing.expectEqualDeep(Seen{ .values = 12 }, seen);

            // Older versions give another answer to these. See `hasTruthTestOfNotInNothing`.
            if (!is_old) {
                seen = .{};
                try compare(arena, space, sqlite3, &.{}, .closed, &.{
                    "2 IS (1 NOT IN ())", "2 IS NOT (1 NOT IN ())", "2 IS (1 NOT IN ()) COLLATE nocase",
                }, &seen);
                try testing.expectEqualDeep(Seen{ .values = 3 }, seen);
            }

            seen = .{};
            try compare(arena, space, sqlite3, &.{}, .closed, &.{
                "1 BETWEEN 0 OR 1 AND 2",        "1 BETWEEN 0 OR 1 AND 2 AND 3",         "1 BETWEEN 2",                                 "(1 BETWEEN 2) AND 3",
                "1 LIKE 2 BETWEEN 3 ESCAPE 4",   "1 NOT NOT BETWEEN 2 AND 3",            "abs(1 BETWEEN 2, 3)",                         "1 IN 2",
                "1 IN x'00'",                    "1 IN (2,)",                            "1 IN (,2)",                                   "1 IN (DISTINCT 2)",
                "1 IN (2 ORDER BY 3)",           "1 IN (2) (3)",                         "CASE END",                                    "CASE 1 END",
                "CASE WHEN 1 END",               "CASE WHEN 1 ELSE 2 END",               "CASE 1 ELSE 2 END",                           "CASE WHEN 1 THEN 2 THEN 3 END",
                "CASE WHEN 1 WHEN 2 THEN 3 END", "CASE WHEN 1 THEN 2 ELSE 3 ELSE 4 END", "CASE WHEN 1 THEN 2 ELSE 3 WHEN 4 THEN 5 END", "CASE 1, 2 WHEN 3 THEN 4 END",
            }, &seen);
            try testing.expectEqualDeep(Seen{ .unreadable = 24 }, seen);

            // Names in these places, which are also words of a `CASE`.
            seen = .{};
            try compare(arena, space, sqlite3, &.{ "CREATE TABLE t(\"end\", a)", "INSERT INTO t VALUES (1, 2)" }, .{ .after = " FROM t" }, &.{
                "CASE end WHEN end THEN end ELSE end END", "CASE WHEN 0 THEN a ELSE end END", "a IN (end, 2)", "a BETWEEN end AND end + 1", "a IN (no, 2)",
            }, &seen);
            try testing.expectEqualDeep(Seen{ .values = 4, .refused = 1 }, seen);
        }
    }.run);
}

test "sql_expression: trees of BETWEEN, IN and CASE are too deep where they are for sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions have another limit on what is open at the same time.
            if (is_old) return;
            const limit = sql_expression.max_depth;
            var sources: std.ArrayList([]const u8) = .empty;
            for ([_]usize{ limit - 1, limit }) |count| {
                for ([_][2][]const u8{
                    .{ "", " BETWEEN 0 AND 1" },
                    .{ "", " IN (1, 2)" },
                    .{ "CASE ", " WHEN 1 THEN 2 END" },
                }) |around| try sources.append(arena, try repeated(arena, around[0], around[1], count));
            }
            for ([_]usize{ limit / 2 - 1, limit / 2 }) |count| {
                try sources.append(arena, try repeated(arena, "", " NOT BETWEEN 0 AND 1", count));
                try sources.append(arena, try repeated(arena, "", " NOT IN (1, 2)", count));
            }
            var seen: Seen = .{};
            try compare(arena, space, sqlite3, &.{}, .{}, sources.items, &seen);
            try testing.expectEqualDeep(Seen{ .values = 5, .refused = 5 }, seen);
        }
    }.run);
}

test "sql_expression: trees are too deep where they are for sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            var seen: Seen = .{};
            const limit = sql_expression.max_depth;
            var sources: std.ArrayList([]const u8) = .empty;
            for ([_]usize{ limit - 1, limit }) |count| {
                try sources.append(arena, try repeated(arena, "", "+1", count));
                // Older versions have another limit on what is open at the same time, and count `COLLATE` in another way.
                if (is_old) continue;
                for ([_][2][]const u8{
                    .{ "NOT ", "" },
                    .{ "- ", "" },
                    .{ "+ ", "" },
                    .{ "~", "" },
                    .{ "", " AND 1" },
                    .{ "", " LIKE 1" },
                    .{ "", " COLLATE nocase" },
                    .{ "CAST(", " AS INT)" },
                }) |around| try sources.append(arena, try repeated(arena, around[0], around[1], count));
            }
            if (is_old) {
                // The text that azito writes has too many parentheses for them.
                var log: Io.Writer.Allocating = .init(arena);
                errdefer std.debug.print("{s}", .{log.written()});
                for (sources.items, [_]bool{ true, false }) |source, is_accepted| {
                    const sql = try std.mem.concat(arena, u8, &.{ "SELECT ", source });
                    const answers = try statements.run(arena, space, sqlite3, ":memory:", &.{.{ .sql = sql, .columns = 1 }}, &log.writer);
                    if (is_accepted) {
                        try testing.expectEqual(null, answers[0].refusal);
                        _ = try write(arena, source);
                    } else {
                        try testing.expectEqualStrings(too_deep, reasonOf(answers[0].refusal orelse return error.NotRefused));
                        try testing.expectError(error.TooDeep, write(arena, source));
                    }
                }
                return;
            }
            for ([_]usize{ 499, 500 }) |count| try sources.append(arena, try repeated(arena, "", " NOT LIKE 1", count));
            try sources.append(arena, try repeated(arena, "(", ")", 1001));
            try compare(arena, space, sqlite3, &.{}, .{}, sources.items, &seen);
            // Of each pair, only a row of `+` is fine even when it is longer.
            try testing.expectEqualDeep(Seen{ .values = 12, .refused = 9 }, seen);
        }
    }.run);
}

/// `1` with `before` and `after` around it `count` times.
fn repeated(arena: Allocator, before: []const u8, after: []const u8, count: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..count) |_| try out.appendSlice(arena, before);
    try out.append(arena, '1');
    for (0..count) |_| try out.appendSlice(arena, after);
    return out.items;
}

test "sql_expression: names mean the same after they are written" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            var seen: Seen = .{};
            try compare(arena, space, sqlite3, &.{
                "CREATE TABLE t(a, \"b c\", \"d\"\"e\", [f`g], \"h]\", left, indexed, \"cast\", \"true\", n TEXT COLLATE nocase, \"NULL\")",
                "INSERT INTO t VALUES (1, 2, 3, 4, 5, 6, 7, 8, 9, 'Ab', 11)",
            }, .{ .after = " FROM t" }, &.{
                "a",            "A + 1",       "t.a",           "main.t.a",           "\"main\".[t].`a`",        "'main'.'t'.'a'",
                "\"b c\"",      "[b c]",       "t.'b c'",       "\"d\"\"e\"",         "`d\"e`",                  "`f``g`",
                "t.[f`g]",      "\"h]\"",      "left",          "t.left",             "indexed",                 "t.cast",
                "\"cast\"",     "true",        "\"true\"",      "t.true",             "2 IS true",               "2 IS false",
                "2 IS (true)",  "2 IS [true]", "2 IS NOT true", "\"NULL\"",           "NULL",                    "n = 'aB'",
                "+n = 'aB'",    "'aB' = n",    "(n) = 'aB'",    "n || '' = 'aB'",     "count(*)",                "count(DISTINCT a)",
                "max(a, left)", "u.a",         "main.u.a",      "no",                 "a.t",                     "temp.t.a",
                "`no such`",    "a + + + a",   "CAST(a AS)",    "CAST(n AS \"INT\")", "'aB' = n COLLATE binary",
            }, &seen);
            // Only the names that `t` does not have are refused.
            try testing.expectEqualDeep(Seen{ .values = 41, .refused = 6 }, seen);
        }
    }.run);
}

/// Every keyword of sqlite3, and some words that work as one only in certain places.
pub const words =
    \\ABORT ACTION ADD AFTER ALL ALTER ALWAYS ANALYZE AND AS ASC ATTACH AUTOINCREMENT BEFORE BEGIN BETWEEN BY CASCADE CASE CAST
    \\CHECK COLLATE COLUMN COMMIT CONFLICT CONSTRAINT CREATE CROSS CURRENT CURRENT_DATE CURRENT_TIME CURRENT_TIMESTAMP DATABASE
    \\DEFAULT DEFERRABLE DEFERRED DELETE DESC DETACH DISTINCT DO DROP EACH ELSE END ESCAPE EXCEPT EXCLUDE EXCLUSIVE EXISTS EXPLAIN
    \\FAIL FALSE FILTER FIRST FOLLOWING FOR FOREIGN FROM FULL GENERATED GLOB GROUP GROUPS HAVING IF IGNORE IMMEDIATE IN INDEX INDEXED
    \\INITIALLY INNER INSERT INSTEAD INTERSECT INTO IS ISNULL JOIN KEY LAST LEFT LIKE LIMIT MATCH MATERIALIZED NATURAL NO NOT
    \\NOTHING NOTNULL NULL NULLS OF OFFSET ON OR ORDER OTHERS OUTER OVER PARTITION PLAN PRAGMA PRECEDING PRIMARY QUERY RAISE
    \\RANGE RECURSIVE REFERENCES REGEXP REINDEX RELEASE RENAME REPLACE RESTRICT RETURNING RIGHT ROLLBACK ROW ROWID ROWS SAVEPOINT SELECT
    \\SET STORED STRICT TABLE TEMP TEMPORARY THEN TIES TO TRANSACTION TRIGGER TRUE UNBOUNDED UNION UNIQUE UPDATE USING VACUUM VALUES
    \\VIEW VIRTUAL WHEN WHERE WINDOW WITH WITHIN WITHOUT
;

test "sql_expression: the same words can be names" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            var sources: std.ArrayList([]const u8) = .empty;
            var iterator = std.mem.tokenizeAny(u8, words, " \n");
            while (iterator.next()) |word| {
                for ([_][2][]const u8{
                    .{ "+", "" },          .{ "x.", "" },          .{ "", ".x" },            .{ "", "(1)" },
                    .{ "1 COLLATE ", "" }, .{ "CAST(1 AS ", ")" }, .{ "CAST(1 AS x ", ")" }, .{ "1 ", " 2" },
                    .{ "1 NOT ", " 2" },   .{ "1 ", "" },          .{ "f(", " 1)" },
                }, 0..) |around, i| {
                    // Older versions do not take these words as names of functions.
                    const is_join_word = azito.create_table.keywords.get(word) == .name_only;
                    if (is_old and is_join_word and i == 3) continue;
                    try sources.append(arena, try std.mem.concat(arena, u8, &.{ around[0], word, around[1] }));
                }
            }
            var seen: Seen = .{};
            try compare(arena, space, sqlite3, &.{}, .closed, sources.items, &seen);
            errdefer std.debug.print("{any}\n", .{seen});
            try testing.expect(seen.values > 150);
            try testing.expect(seen.refused > 300);
            try testing.expect(seen.unreadable > 700);
            try testing.expect(seen.unsupported < 40);
        }
    }.run);
}

/// Makes expressions of constants, as a list of tokens. Most operands have no parentheses around them, so what belongs
/// together is up to the precedence.
const Generator = struct {
    arena: Allocator,
    random: std.Random,
    tokens: std.ArrayList([]const u8) = .empty,
    /// Whether to also make `BETWEEN`, `IN` and `CASE`.
    has_word_forms: bool = false,

    const constants = [_][]const u8{
        "0",                   "1",                   "2",                  "3",   "10",      "007",  "0x1F", "1.5",     ".5",    "2.",
        "1e2",                 "25E-1",               "''",                 "'a'", "'B'",     "'12'", "'3x'", "'-1.50'", "'%'",   "'a_'",
        "'it''s'",             "'\"'",                "x'31'",              "X''", "x'0061'", "NULL", "null", "true",    "FALSE",
        "'é'",
        "9223372036854775807", "9223372036854775809", "0xFFFFFFFFFFFFFFFF",
    };
    const infix = [_][]const u8{
        "OR",   "AND",      "=",    "==",       "<>",   "!=", "IS", "IS NOT", "<", "<=", ">", ">=", "&", "|", "<<", ">>", "+", "-", "*", "/", "%", "||",
        "LIKE", "NOT LIKE", "GLOB", "NOT GLOB", "like",
    };
    const prefix = [_][]const u8{ "NOT", "-", "+", "~" };
    const postfix = [_][]const u8{ "ISNULL", "NOTNULL", "NOT NULL" };
    const types = [_][]const u8{ "INT", "text", "REAL", "BLOB", "NUMERIC", "\"INT\"", "VARCHAR ( 10 )", "DECIMAL ( +3 , -1 )", "" };
    const collations = [_][]const u8{ "nocase", "BINARY", "\"rtrim\"", "'NOCASE'" };
    const functions = [_]struct { []const u8, usize }{
        .{ "abs", 1 },    .{ "\"length\"", 1 }, .{ "[typeof]", 1 }, .{ "`quote`", 1 }, .{ "Hex", 1 },     .{ "coalesce", 3 },
        .{ "max", 2 },    .{ "min", 3 },        .{ "ifnull", 2 },   .{ "nullif", 2 },  .{ "replace", 3 }, .{ "like", 2 },
        .{ "substr", 2 },
    };

    fn make(self: *Generator) ![]const u8 {
        self.tokens = .empty;
        try self.expression(self.random.intRangeAtMost(usize, 1, 5));
        // Some are broken, to compare what is refused.
        if (self.random.uintLessThan(u8, 6) == 0) try self.damage();
        var out: std.ArrayList(u8) = .empty;
        for (self.tokens.items, 0..) |token, i| {
            // There is always something in between, because two signs without a blank would start a comment.
            if (i > 0) try out.appendSlice(self.arena, self.pick(&.{ " ", " ", " ", " ", "  ", "\t", "/**/", " /* - ( ' */ " }));
            try out.appendSlice(self.arena, token);
        }
        return out.items;
    }

    fn expression(self: *Generator, depth: usize) Allocator.Error!void {
        if (depth == 0) return self.add(self.pick(&constants));
        if (self.has_word_forms and self.random.uintLessThan(u8, 3) == 0) return self.wordForm(depth);
        switch (self.random.uintLessThan(u8, 32)) {
            0...15 => {
                try self.expression(self.below(depth));
                try self.add(self.pick(&infix));
                try self.expression(self.below(depth));
            },
            16...20 => {
                try self.add(self.pick(&prefix));
                try self.expression(depth - 1);
            },
            21, 22 => {
                try self.expression(depth - 1);
                try self.add(self.pick(&postfix));
            },
            23...25 => {
                try self.add("(");
                try self.expression(depth - 1);
                try self.add(")");
            },
            26 => {
                try self.expression(self.below(depth));
                try self.add("LIKE");
                try self.expression(self.below(depth));
                try self.add("ESCAPE");
                // Mostly a single character, because anything else is refused.
                if (self.random.uintLessThan(u8, 8) == 0) try self.expression(1) else try self.add(self.pick(&.{ "'a'", "'%'", "1" }));
            },
            27, 28 => {
                try self.expression(depth - 1);
                try self.add("COLLATE");
                try self.add(self.pick(&collations));
            },
            29 => {
                try self.add("CAST");
                try self.add("(");
                try self.expression(depth - 1);
                try self.add("AS");
                try self.add(self.pick(&types));
                try self.add(")");
            },
            else => {
                const name, const count = functions[self.random.uintLessThan(usize, functions.len)];
                try self.add(name);
                try self.add("(");
                for (0..count) |i| {
                    if (i > 0) try self.add(",");
                    try self.expression(self.below(depth));
                }
                try self.add(")");
            },
        }
    }

    fn wordForm(self: *Generator, depth: usize) Allocator.Error!void {
        switch (self.random.uintLessThan(u8, 3)) {
            0 => {
                try self.expression(self.below(depth));
                if (self.random.boolean()) try self.add("NOT");
                try self.add("BETWEEN");
                try self.expression(self.below(depth));
                try self.add("AND");
                try self.expression(self.below(depth));
            },
            1 => {
                try self.expression(self.below(depth));
                if (self.random.boolean()) try self.add("NOT");
                try self.add("IN");
                try self.add("(");
                for (0..self.random.uintLessThan(usize, 4)) |i| {
                    if (i > 0) try self.add(",");
                    try self.expression(self.below(depth));
                }
                try self.add(")");
            },
            else => {
                try self.add("CASE");
                if (self.random.boolean()) try self.expression(self.below(depth));
                for (0..self.random.intRangeAtMost(usize, 1, 3)) |_| {
                    try self.add("WHEN");
                    try self.expression(self.below(depth));
                    try self.add("THEN");
                    try self.expression(self.below(depth));
                }
                if (self.random.boolean()) {
                    try self.add("ELSE");
                    try self.expression(self.below(depth));
                }
                try self.add("END");
            },
        }
    }

    /// Takes out, repeats, or replaces one token.
    fn damage(self: *Generator) !void {
        const tokens = &self.tokens;
        const index = self.random.uintLessThan(usize, tokens.items.len);
        const other = tokens.items[self.random.uintLessThan(usize, tokens.items.len)];
        switch (self.random.uintLessThan(u8, 3)) {
            0 => _ = tokens.orderedRemove(index),
            1 => try tokens.insert(self.arena, index, other),
            else => tokens.items[index] = other,
        }
    }

    fn below(self: *Generator, depth: usize) usize {
        return self.random.uintLessThan(usize, depth);
    }

    fn add(self: *Generator, token: []const u8) Allocator.Error!void {
        if (token.len > 0) try self.tokens.append(self.arena, token);
    }

    fn pick(self: *Generator, from: []const []const u8) []const u8 {
        return from[self.random.uintLessThan(usize, from.len)];
    }
};

/// Whether `x NOT IN ()` is on the right of an `IS` or `IS NOT` anywhere in `expression`.
///
/// Versions before 3.55 take it as the word `TRUE`, also below a `COLLATE`, so the `IS` asks whether its left side is true.
/// The text that azito writes has `NOT (x IN ())` there, which is an ordinary value for them. The tree is the same for both,
/// so this is also true if the source already has the second form.
fn hasTruthTestOfNotInNothing(expression: *const sql_expression.Expression) bool {
    const has = hasTruthTestOfNotInNothing;
    switch (expression.*) {
        .null, .number, .text, .blob, .name, .variable => return false,
        .unary => |unary| return has(unary.operand),
        .binary => |binary| {
            if (binary.operator == .is or binary.operator == .is_not) {
                var right = binary.right;
                while (right.* == .collate) right = right.collate.operand;
                if (right.* == .unary and right.unary.operator == .not) {
                    const operand = right.unary.operand;
                    if (operand.* == .in and operand.in.items.len == 0) return true;
                }
            }
            return has(binary.left) or has(binary.right);
        },
        .match => |match| return has(match.value) or has(match.pattern) or (if (match.escape) |escape| has(escape) else false),
        .between => |between| return has(between.value) or has(between.lower) or has(between.upper),
        .in => |in| {
            for (in.items) |*item| if (has(item)) return true;
            return has(in.value);
        },
        .case => |case| {
            for (case.branches) |*branch| if (has(&branch.when) or has(&branch.then)) return true;
            if (case.operand) |operand| if (has(operand)) return true;
            return if (case.otherwise) |otherwise| has(otherwise) else false;
        },
        .collate => |collate| return has(collate.operand),
        .cast => |cast| return has(cast.operand),
        .call => |call| {
            for (call.arguments) |*argument| if (has(argument)) return true;
            return false;
        },
    }
}

test "sql_expression: NOT IN () is found on the right of IS" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]struct { []const u8, bool }{
        .{ "2 IS (1 NOT IN ())", true },
        .{ "2 IS NOT (1 NOT IN ())", true },
        .{ "2 IS (1 NOT IN ()) COLLATE nocase", true },
        .{ "abs(CASE WHEN 1 IN (3, 2 IS (1 NOT IN ())) THEN 1 END)", true },
        .{ "2 IS 1 NOT IN ()", false },
        .{ "(1 NOT IN ()) IS 2", false },
        .{ "2 IS (1 IN ())", false },
        .{ "2 IS (1 NOT IN (3))", false },
        .{ "2 IS +(1 NOT IN ())", false },
        .{ "2 = (1 NOT IN ())", false },
    }) |case| {
        errdefer std.debug.print("source: {s}\n", .{case[0]});
        const expression = try sql_expression.parse(arena.allocator(), case[0]);
        try testing.expectEqual(case[1], hasTruthTestOfNotInNothing(&expression));
    }
}

/// Compares random expressions of all seeds.
fn compareRandom(space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool, has_word_forms: bool) !void {
    const per_seed = 300;
    var seen: Seen = .{};
    for (0..seeds.count) |seed| {
        errdefer std.debug.print("seed: {d}\n", .{seed});
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var prng: std.Random.DefaultPrng = .init(seed);
        var generator: Generator = .{ .arena = arena, .random = prng.random(), .has_word_forms = has_word_forms };
        var sources: [per_seed][]const u8 = undefined;
        for (&sources) |*source| while (true) {
            source.* = try generator.make();
            if (!is_old) break;
            const expression = sql_expression.parse(arena, source.*) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                else => break,
            };
            if (!hasTruthTestOfNotInNothing(&expression)) break;
        };
        try compare(arena, space, sqlite3, &.{}, .closed, &sources, &seen);
    }
    // The comparison means little if few of them have a value.
    errdefer std.debug.print("{any}\n", .{seen});
    try testing.expect(seen.values >= seeds.count * per_seed * 7 / 10);
    try testing.expect(seen.unreadable >= seeds.count * per_seed / 20);
    try testing.expect(seen.refused > 0);
    try testing.expect(seen.unsupported <= seeds.count * per_seed / 100);
}

test "sql_expression: random expressions of constants have the same value after they are written" {
    try forEach(struct {
        fn run(_: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            try compareRandom(space, sqlite3, is_old, false);
        }
    }.run);
}

test "sql_expression: random expressions with BETWEEN, IN and CASE have the same value after they are written" {
    try forEach(struct {
        fn run(_: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            try compareRandom(space, sqlite3, is_old, true);
        }
    }.run);
}
