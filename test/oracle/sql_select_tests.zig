//! Tests that compare how `azito.sql_select` reads a statement with how the real sqlite3 does.
//!
//! sqlite3 cannot be asked for its tree. Instead, it answers both the source and the text that azito writes from its tree,
//! so a part that azito takes for something else gives other rows. Where azito refuses the grammar, sqlite3 has to refuse it
//! at the same place.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;
const azito = @import("azito");
const oracle = @import("sqlite3.zig");
const seeds = @import("seeds.zig");
const statements = @import("statements.zig");
const Workspace = @import("workspace.zig").Workspace;
const sql_select = azito.sql_select;

/// The tables that every statement can use.
const setup = [_][]const u8{
    "CREATE TABLE t(a INTEGER PRIMARY KEY, b TEXT, c)",
    "CREATE INDEX i ON t(b)",
    "INSERT INTO t VALUES (1, 'x', 5), (2, 'Y', NULL), (3, NULL, 2.5), (4, 'x', 'z'), (5, 'y', 5), (6, 'X', x'00'), (7, '10', -1)",
    "CREATE TABLE a(id INTEGER PRIMARY KEY, k, x TEXT COLLATE NOCASE)",
    "INSERT INTO a VALUES (1, 1, 'P'), (2, 2, 'q'), (3, NULL, 'r')",
    "CREATE TABLE b(id INTEGER PRIMARY KEY, k INT, y TEXT)",
    "INSERT INTO b VALUES (1, 1, 'p'), (2, 1, 'pp'), (3, 3, 'Q'), (4, NULL, 'n')",
    "CREATE INDEX b_k ON b(k)",
};
/// Each of them has as many.
const table_columns = 3;

/// How many times each kind of result came up.
const Seen = struct {
    /// Both texts gave the same rows.
    answered: usize = 0,
    /// azito read it, and sqlite3 refused both texts for the same reason, which is not the grammar.
    refused: usize = 0,
    /// sqlite3 and azito both found a mistake in the grammar.
    ungrammatical: usize = 0,
    /// azito does not read it yet, so nothing was compared.
    unsupported: usize = 0,
};

/// What azito makes of a source.
const Reading = union(enum) {
    /// The text written from the tree, and how many columns its rows have.
    written: struct { sql: []const u8, columns: usize },
    /// The message that sqlite3 should give. null if it finds the mistake only after the place where azito stops.
    ungrammatical: ?[]const u8,
    /// An `ON` or `USING` after a `NATURAL JOIN`. sqlite3 refuses it only after it has looked up the tables, so it can find
    /// something else first.
    needless_condition,
    too_deep,
    unsupported,

    fn of(arena: Allocator, source: []const u8) !Reading {
        var reader: sql_select.Reader = .init(arena, source);
        const select = reader.next() catch |err| switch (err) {
            // No source here has such a number, or so many `SELECT`s.
            error.OutOfMemory, error.VariableOutOfRange, error.TooManySelects => |e| return e,
            error.TooDeep => return .too_deep,
            error.Unsupported => return .unsupported,
            error.Syntax, error.Unreadable => {
                const span = reader.refused.?;
                const text = source[span.start..span.end];
                if (err == error.Unreadable) return .{ .ungrammatical = try std.fmt.allocPrint(arena, "unrecognized token: \"{s}\"", .{text}) };
                // Two clauses that do not go together. sqlite3 reads on, and does not say where they are.
                const is_condition = std.ascii.eqlIgnoreCase(text, "ON") or std.ascii.eqlIgnoreCase(text, "USING");
                if (is_condition and std.ascii.findIgnoreCase(source, "NATURAL") != null) return .needless_condition;
                for ([_][]const u8{ "ON", "USING", "UNION", "EXCEPT", "INTERSECT" }) |word| {
                    if (std.ascii.eqlIgnoreCase(text, word)) return .{ .ungrammatical = null };
                }
                // At the end, sqlite3 finds the `;` that `statements.run` adds.
                return .{ .ungrammatical = try std.fmt.allocPrint(arena, "near \"{s}\": syntax error", .{if (text.len == 0) ";" else try withSingleSpaces(arena, text)}) };
            },
        } orelse return error.NoStatement;
        try testing.expectEqual(null, try reader.next());

        const sql = try std.fmt.allocPrint(arena, "{f}", .{&select});
        var again: sql_select.Reader = .init(arena, sql);
        try testing.expectEqualDeep(@as(?sql_select.Select, select), try again.next());
        var columns: usize = 0;
        for (select.columns) |column| {
            const has_table = switch (column) {
                .value => {
                    columns += 1;
                    continue;
                },
                .all => select.from.len == 1,
                .all_of => |name| if (select.from.len == 1 and select.from[0].object == .table)
                    std.ascii.eqlIgnoreCase(name, select.from[0].alias orelse select.from[0].object.table.name)
                else
                    false,
            };
            // How many columns a `*` stands for depends on the join. `statements.run` fails if sqlite3 answers such a statement.
            // sqlite3 refuses a `*` without its table, but `statements.run` would mind that the number of columns is wrong.
            if (!has_table) return .{ .written = .{ .sql = sql, .columns = 0 } };
            columns += table_columns;
        }
        return .{ .written = .{ .sql = sql, .columns = columns } };
    }
};

/// Compares every one of `sources`.
fn compare(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, sources: []const []const u8, seen: *Seen) !void {
    var log: Io.Writer.Allocating = .init(arena);
    errdefer std.debug.print("{s}", .{log.written()});

    var list: std.ArrayList(statements.Statement) = .empty;
    for (setup) |sql| try list.append(arena, .{ .sql = sql, .columns = 0 });
    const readings = try arena.alloc(Reading, sources.len);
    for (sources, readings) |source, *reading| {
        errdefer std.debug.print("source: {s}\n", .{source});
        reading.* = try .of(arena, source);
        switch (reading.*) {
            .written => |written| for ([_][]const u8{ source, written.sql }) |sql| try list.append(arena, .{ .sql = sql, .columns = written.columns }),
            // Without columns, sqlite3 gets the source with no other SQL around it, so its message is about the source only.
            .ungrammatical, .needless_condition, .too_deep => try list.append(arena, .{ .sql = source, .columns = 0 }),
            .unsupported => {},
        }
    }
    const answers = try statements.run(arena, space, sqlite3, ":memory:", list.items, &log.writer);
    for (answers[0..setup.len]) |answer| try testing.expectEqual(null, answer.refusal);

    var rest = answers[setup.len..];
    for (sources, readings) |source, reading| {
        if (reading == .unsupported) {
            seen.unsupported += 1;
            continue;
        }
        const answer = rest[0];
        rest = rest[1..];
        errdefer std.debug.print("source: {s}\nsqlite3: {any} {?s}\n", .{ source[0..@min(source.len, 1000)], answer.rows, answer.refusal });
        const reason = if (answer.refusal) |message| reasonOf(message) else null;
        switch (reading) {
            .written => |written| {
                const answer_to_written = rest[0];
                rest = rest[1..];
                errdefer std.debug.print("azito: {s}\nafter azito: {any} {?s}\n", .{ written.sql, answer_to_written.rows, answer_to_written.refusal });
                if (reason) |text| {
                    try testing.expect(!isAboutGrammar(text));
                    try testing.expectEqualStrings(text, reasonOf(answer_to_written.refusal orelse return error.NotRefused));
                    seen.refused += 1;
                } else {
                    try testing.expectEqual(null, answer_to_written.refusal);
                    seen.answered += 1;
                }
                try testing.expectEqualDeep(answer.rows, answer_to_written.rows);
            },
            .ungrammatical => |message| {
                const text = reason orelse return error.NotRefused;
                try testing.expect(isAboutGrammar(text));
                // Here sqlite3 says what is wrong with the words, and azito only where they are.
                const same = if (std.mem.cut(u8, text, " join type: ")) |parts|
                    try std.fmt.allocPrint(arena, "near \"{s}\": syntax error", .{parts[1]})
                else
                    text;
                if (message) |expected| try testing.expectEqualStrings(expected, same);
                seen.ungrammatical += 1;
            },
            .needless_condition => {
                try testing.expect(reason != null);
                seen.refused += 1;
            },
            .too_deep => {
                try testing.expect(std.mem.startsWith(u8, reason orelse return error.NotRefused, "Expression tree is too large"));
                seen.refused += 1;
            },
            .unsupported => unreachable, // It was skipped above.
        }
    }
}

/// The tokens of `text` with one space between them, as sqlite3 writes the words of a join.
fn withSingleSpaces(arena: Allocator, text: []const u8) ![]const u8 {
    var tokenizer: azito.sql_token.Tokenizer = .{ .source = text };
    var out: std.ArrayList(u8) = .empty;
    while (try tokenizer.next()) |token| {
        if (out.items.len > 0) try out.append(arena, ' ');
        try out.appendSlice(arena, text[token.start..token.end]);
    }
    return out.items;
}

/// The reason in a message of sqlite3, without the line number before it and the SQL after it.
fn reasonOf(message: []const u8) []const u8 {
    const line = message[0 .. std.mem.findScalar(u8, message, '\n') orelse message.len];
    return (std.mem.cut(u8, line, ": ") orelse return line)[1];
}

fn isAboutGrammar(reason: []const u8) bool {
    for ([_][]const u8{ "syntax error", "unrecognized token", "incomplete input", "a JOIN clause is required before ", " join type: ", " clause should come after " }) |part| {
        if (std.mem.find(u8, reason, part) != null) return true;
    }
    return false;
}

/// Runs `function` with each sqlite3.
fn forEach(comptime function: fn (Allocator, Workspace, oracle.Sqlite3) anyerror!void) !void {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            try function(arena.allocator(), space, sqlite3);
        }
    }.run);
}

/// Whether sqlite3 is older than the one that azito follows. Older ones have no `RIGHT` and `FULL` joins, or take less of them.
fn isOld(space: Workspace, sqlite3: oracle.Sqlite3) !bool {
    const result = try sqlite3.run(space, ":memory:", &.{"SELECT sqlite_version();"}, .{});
    defer result.deinit(space.gpa);
    return !try oracle.atLeastVersion(std.mem.trim(u8, result.stdout, "\r\n"), 3, 55);
}

/// The output of sqlite3 for `sql`, with the names of the columns.
fn output(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, sql: []const u8) ![]const u8 {
    const result = try sqlite3.run(space, ":memory:", &(setup ++ .{ ".headers on", sql }), .{});
    defer result.deinit(space.gpa);
    errdefer std.debug.print("sql: {s}\n{s}{s}\n", .{ sql, result.stdout, result.stderr });
    if (!result.term.success()) return error.Sqlite3Failed;
    return arena.dupe(u8, result.stdout);
}

test "sql_select: well-known differences have the answers of sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3) !void {
            for ([_][2][]const u8{
                .{ "SELECT a AS a FROM t ORDER BY a LIMIT 1, 2", "a\n2\n3\n" },
                .{ "SELECT 1 x, 2 \"y z\", 3 'q'", "x|y z|q\n1|2|3\n" },
                .{ "SELECT 1 AS one; SELECT 2 AS two", "one\n1\ntwo\n2\n" },
                .{ "SELECT count(*) AS n FROM t NOT INDEXED", "n\n7\n" },
                .{ "SELECT t.* FROM t LIMIT 1", "a|b|c\n1|x|5\n" },
                .{ "SELECT 1 AS x, 'p' AS y UNION ALL SELECT a, 'q' FROM t WHERE a < 4 EXCEPT SELECT 2, 'q' ORDER BY x DESC, y LIMIT 2", "x|y\n3|q\n1|p\n" },
                .{ "SELECT a over FROM t offset ORDER BY b DESC NULLS FIRST, offset.a LIMIT 2", "over\n3\n5\n" },
            }) |case| {
                errdefer std.debug.print("source: {s}\n", .{case[0]});
                try testing.expectEqualStrings(case[1], try output(arena, space, sqlite3, case[0]));
                var written: Io.Writer.Allocating = .init(arena);
                var reader: sql_select.Reader = .init(arena, case[0]);
                while (try reader.next()) |select| try written.writer.print("{f};", .{&select});
                try testing.expectEqualStrings(case[1], try output(arena, space, sqlite3, written.written()));
            }
        }
    }.run);
}

test "sql_select: mistakes in the grammar are refused at the place where sqlite3 refuses them" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3) !void {
            const sources = [_][]const u8{
                "SELECT a FROM t OFFSET 1",           "SELECT 1,;",                       "SELECT;",                                               "SELECT",
                "SELECT a, FROM t",                   "FROM t",                           "foo",                                                   "SELECT DISTINCT ALL 1",
                "SELECT 1 x y",                       "SELECT 1 left",                    "SELECT * x FROM t",                                     "SELECT main.t.* FROM t",
                "SELECT cast.* FROM t AS cast",       "SELECT 1 )",                       "SELECT (1",                                             "SELECT (1) over (x)",
                "SELECT (1) over x",                  "SELECT 1 over x",                  "SELECT 1 THEN 2",                                       "SELECT 1 ESCAPE 2",
                "SELECT CASE 1 END",                  "SELECT abs(1 AS x)",               "SELECT CAST(1) x",                                      "SELECT 1 FROM WHERE 1",
                "SELECT 1 FROM main.t.a",             "SELECT 1 FROM t ON 1",             "SELECT 1 FROM t USING (a)",                             "SELECT 1 FROM t NOT x",
                "SELECT 1 FROM t INDEXED i",          "SELECT 1 FROM t NOT INDEXED x",    "SELECT 1 FROM t WHERE",                                 "SELECT 1 FROM t WHERE 1 x",
                "SELECT 1 FROM t GROUP a",            "SELECT 1 FROM t GROUP BY",         "SELECT 1 FROM t GROUP BY a DESC",                       "SELECT 1 FROM t HAVING 1 GROUP BY a",
                "SELECT 1 FROM t ORDER BY a FIRST",   "SELECT 1 FROM t ORDER BY NULLS",   "SELECT 1 FROM t ORDER BY a NULLS",                      "SELECT 1 FROM t LIMIT 1 ORDER BY a",
                "SELECT 1 LIMIT 1, 2 OFFSET 3",       "SELECT 1 LIMIT 1, 2, 3",           "SELECT 1 LIMIT ALL",                                    "SELECT 1 OFFSET 0 LIMIT 1",
                "SELECT 1 ORDER BY 1 UNION SELECT 2", "SELECT 1 LIMIT 1 EXCEPT SELECT 2", "SELECT 1 ^ 2",                                          "SELECT 12ab FROM t",
                "SELECT 1 EXCEPT ALL SELECT 2",       "SELECT 1 INTERSECT ALL SELECT 2",  "SELECT 1 UNION DISTINCT SELECT 2",                      "SELECT 1 UNION ALL ALL SELECT 2",
                "SELECT 1 UNION (SELECT 2)",          "SELECT 1 UNION",                   "SELECT 1 UNION SELECT 2 ORDER BY 1 UNION ALL SELECT 3", "SELECT 1 UNION WITH x AS (SELECT 1) SELECT 2",
                "SELECT 1 FROM t WHERE (1 ! 2)",      "SELECT 1 ) ^",                     "SELECT 1 THEN ^",                                       "SELECT 1, window \"b\" AS c",
                "SELECT 'a",
            };
            var seen: Seen = .{};
            try compare(arena, space, sqlite3, &sources, &seen);
            // `NULLS` is a name there, which no column has.
            try testing.expectEqualDeep(Seen{ .ungrammatical = sources.len - 1, .refused = 1 }, seen);
        }
    }.run);
}

test "sql_select: what azito does not read yet follows the grammar of sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3) !void {
            const sources = [_][]const u8{
                "SELECT 1 FROM t, (VALUES (2))",                          "SELECT 1 FROM t JOIN t u ON (SELECT 1)",   "SELECT 1 FROM t LEFT JOIN json_each('[]')",
                "SELECT 1 FROM (WITH x AS (SELECT 2) SELECT * FROM x)",   "SELECT 1 FROM ((VALUES (1)))",             "SELECT 1 FROM json_each('[]')",
                "SELECT (SELECT 1)",                                      "SELECT 1 WHERE EXISTS (SELECT 1)",         "SELECT 1 FROM t WHERE a IN (SELECT 2)",
                "WITH x AS (SELECT 1) SELECT 2",                          "SELECT 1 UNION VALUES (2)",                "SELECT 1 EXCEPT SELECT (SELECT 2) ORDER BY 1",
                "SELECT 1 INTERSECT SELECT 2 FROM (SELECT (SELECT 2))",   "SELECT 1 UNION ALL VALUES (1), (2)",       "SELECT count(*) OVER () FROM t",
                "SELECT count(*) OVER w FROM t WINDOW w AS (ORDER BY a)", "SELECT 1 FROM t WINDOW w AS (ORDER BY a)", "VALUES (1)",
            };
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}", .{log.written()});
            var list: [setup.len + sources.len]statements.Statement = undefined;
            for (setup, list[0..setup.len]) |sql, *statement| statement.* = .{ .sql = sql, .columns = 0 };
            for (sources, list[setup.len..]) |sql, *statement| {
                errdefer std.debug.print("source: {s}\n", .{sql});
                try testing.expectEqual(.unsupported, std.meta.activeTag(try Reading.of(arena, sql)));
                statement.* = .{ .sql = sql, .columns = 1 };
            }
            for (list, try statements.run(arena, space, sqlite3, ":memory:", &list, &log.writer)) |statement, answer| {
                errdefer std.debug.print("source: {s}\n{?s}\n", .{ statement.sql, answer.refusal });
                try testing.expectEqual(null, answer.refusal);
            }
        }
    }.run);
}

test "sql_select: the same words can be names of columns and tables" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var sources: std.ArrayList([]const u8) = .empty;
            var iterator = std.mem.tokenizeAny(u8, @import("sql_expression_tests.zig").words, " \n");
            while (iterator.next()) |word| {
                for ([_][2][]const u8{
                    .{ "SELECT ", " FROM t" },
                    .{ "SELECT ", ".* FROM t" },
                    .{ "SELECT 1 ", "" },
                    .{ "SELECT 1 ", " FROM t" },
                    .{ "SELECT abs(1) ", ", 2" },
                    .{ "SELECT 1 AS ", "" },
                    .{ "SELECT * ", "" },
                    .{ "SELECT 1 FROM ", "" },
                    .{ "SELECT 1 FROM main.", "" },
                    .{ "SELECT 1 FROM t ", " LIMIT 1" },
                    .{ "SELECT 1 FROM t AS ", " LIMIT 1" },
                    .{ "SELECT 1 FROM t INDEXED BY ", "" },
                    .{ "SELECT 1 FROM t WHERE 1 ", "" },
                    .{ "SELECT 1 FROM t GROUP BY a ", "" },
                    .{ "SELECT 1 FROM t ORDER BY a ", "" },
                    .{ "SELECT 1 FROM t ORDER BY a NULLS ", "" },
                    .{ "SELECT 1 LIMIT 1 ", " 1" },
                    .{ "", " 1" },
                }) |around| try sources.append(arena, try std.mem.concat(arena, u8, &.{ around[0], word, around[1] }));
            }
            var seen: Seen = .{};
            try compare(arena, space, sqlite3, sources.items, &seen);
            errdefer std.debug.print("{any}\n", .{seen});
            try testing.expect(seen.answered > 500);
            try testing.expect(seen.refused > 300);
            try testing.expect(seen.ungrammatical > 1000);
            try testing.expect(seen.unsupported < 150);
        }
    }.run);
}

test "sql_select: a value of LIMIT is too deep where it is for sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3) !void {
            // A chain of `+1` needs only one place on the stack of sqlite3, so older versions have the same limit.
            const chain = try std.mem.concat(arena, u8, &@as([azito.sql_expression.max_depth - 1][]const u8, @splat("+1")));
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}", .{log.written()});
            for ([_]struct { []const u8, usize }{
                .{ "SELECT 1 WHERE 1", chain.len },              .{ "SELECT 1 LIMIT 1", chain.len - 2 },
                .{ "SELECT 1 LIMIT 1 OFFSET 1", chain.len - 2 }, .{ "SELECT 1 LIMIT 1, 1", chain.len - 2 },
            }) |case| {
                const deepest = try std.mem.concat(arena, u8, &.{ case[0], chain[0..case[1]] });
                const too_deep = try std.mem.concat(arena, u8, &.{ deepest, "+1" });
                errdefer std.debug.print("source: {s}\n", .{case[0]});
                const answers = try statements.run(arena, space, sqlite3, ":memory:", &.{
                    .{ .sql = deepest, .columns = 1 }, .{ .sql = too_deep, .columns = 1 },
                }, &log.writer);
                try testing.expectEqual(null, answers[0].refusal);
                try testing.expect(try Reading.of(arena, deepest) == .written);
                try testing.expect(std.mem.startsWith(u8, reasonOf(answers[1].refusal orelse return error.NotRefused), "Expression tree is too large"));
                try testing.expect(try Reading.of(arena, too_deep) == .too_deep);
            }
        }
    }.run);
}

test "sql_select: joins have the same rows after they are written" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3) !void {
            const common = [_][]const u8{
                "a, b",                                                 "a JOIN b",                                                   "a INNER JOIN b ON a.k = b.k",                      "a CROSS JOIN b ON a.k < b.k",
                "a, b ON a.k = b.k",                                    "a, b USING(k)",                                              "a LEFT JOIN b ON a.k = b.k",                       "a LEFT OUTER JOIN b USING (k, id)",
                "a OUTER LEFT JOIN b USING (k)",                        "a NATURAL JOIN b",                                           "a NATURAL LEFT JOIN b",                            "a LEFT NATURAL OUTER JOIN b",
                "a NATURAL CROSS JOIN b",                               "a INNER CROSS INNER JOIN b",                                 "main.a JOIN b NOT INDEXED ON 1",                   "a JOIN b INDEXED BY b_k ON b.k = 1",
                "(a JOIN b ON a.k = b.k)",                              "((a), (b)) WHERE a.id = b.id",                               "a JOIN (b) USING (k)",                             "a LEFT JOIN (b AS c) ON a.id = b.k",
                "a JOIN b LEFT JOIN t ON t.a = a.id AND t.c = b.id",    "a LEFT JOIN (b JOIN t ON t.a = b.k) ON a.id = b.id",         "a LEFT JOIN b ON a.id = b.k JOIN t ON t.a = b.id", "a LEFT JOIN (b LEFT JOIN t ON t.c = b.id) ON a.id = b.k",
                "a JOIN ((b JOIN t ON t.a = b.k) AS c) ON a.id = b.id", "a JOIN (b JOIN t ON t.a = b.k) ON a.k = b.k WHERE a.id > 0",
            };
            const newer = [_][]const u8{
                "a RIGHT JOIN b ON a.k = b.k",                  "a RIGHT OUTER JOIN b USING (k)",                           "a FULL JOIN b ON a.k = b.k",
                "a FULL OUTER JOIN b USING (k)",                "a LEFT RIGHT JOIN b ON a.id = b.k",                        "a NATURAL FULL JOIN b",
                "a FULL JOIN (b INDEXED BY b_k) ON a.id = b.k", "a RIGHT JOIN (b FULL JOIN t ON t.a = b.k) ON a.id = b.id",
            };
            var sources: std.ArrayList([]const u8) = .empty;
            for (common) |from| try sources.append(arena, try std.fmt.allocPrint(arena, "SELECT a.id, a.x, b.id, b.y FROM {s}", .{from}));
            if (!try isOld(space, sqlite3)) {
                for (newer) |from| try sources.append(arena, try std.fmt.allocPrint(arena, "SELECT a.id, a.x, b.id, b.y FROM {s}", .{from}));
            }
            try sources.appendSlice(arena, &.{
                "SELECT c.id, c.y FROM (a JOIN b USING (k)) AS c",                                 "SELECT c.id, d.y FROM (a JOIN b USING (k)) AS c JOIN b d ON c.id = d.k",
                "SELECT c.y FROM ((a JOIN b USING (k)) AS d) AS c",                                "SELECT c.id FROM ((b) AS d) AS c",
                "SELECT c.id FROM (b AS c)",                                                       "SELECT k FROM a JOIN b USING (k)",
                "SELECT a.id, c.id FROM (a JOIN b ON 1) AS c, t",                                  "SELECT a.x, left.x FROM a LEFT JOIN a AS left ON left.id = a.k",
                "SELECT z.k, a.x FROM (SELECT k FROM b WHERE id < 3 ORDER BY id LIMIT 1) AS z, a", "SELECT x, k FROM a LEFT JOIN (SELECT 1 AS k UNION ALL SELECT k FROM b) USING (k)",
                "SELECT max(z) FROM ((SELECT 1 AS z) JOIN (SELECT * FROM (SELECT 2)))",            "SELECT a.x, y FROM a, (b, (SELECT 1))",
            });
            var seen: Seen = .{};
            try compare(arena, space, sqlite3, sources.items, &seen);
            try testing.expectEqualDeep(Seen{ .answered = sources.items.len }, seen);

            // A name that no part of the join has any more.
            seen = .{};
            try compare(arena, space, sqlite3, &.{
                "SELECT c.id FROM a JOIN (b AS c)", "SELECT b.id FROM (b AS d) AS c",   "SELECT c.id FROM a d JOIN ((a JOIN b USING (k)) AS c)",
                "SELECT 1 FROM a, nope",            "SELECT 1 FROM a JOIN b USING (x)", "SELECT id FROM a, b",
            }, &seen);
            try testing.expectEqualDeep(Seen{ .refused = 6 }, seen);
        }
    }.run);
}

test "sql_select: a star over a join has the columns of sqlite3 after it is written" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3) !void {
            for ([_][2][]const u8{
                .{ "SELECT * FROM a, b USING(k)", "id|k|x|id|y\n1|1|P|1|p\n1|1|P|2|pp\n" },
                .{ "SELECT * FROM a, b ON a.k = b.k AND a.x = b.y", "id|k|x|id|k|y\n1|1|P|1|1|p\n" },
                .{ "SELECT * FROM a NATURAL JOIN b", "id|k|x|y\n1|1|P|p\n" },
                .{ "SELECT b.* FROM a LEFT JOIN b ON a.id = b.k AND b.id > 1", "id|k|y\n2|1|pp\n||\n3|3|Q\n" },
                .{ "SELECT * FROM a JOIN (b JOIN t ON t.a = b.k AND b.id = 3) ON a.k = 2", "id|k|x|id|k|y|a|b|c\n2|2|q|3|3|Q|3||2.5\n" },
            }) |case| {
                errdefer std.debug.print("source: {s}\n", .{case[0]});
                try testing.expectEqualStrings(case[1], try output(arena, space, sqlite3, case[0]));
                var reader: sql_select.Reader = .init(arena, case[0]);
                const select = (try reader.next()).?;
                try testing.expectEqualStrings(case[1], try output(arena, space, sqlite3, try std.fmt.allocPrint(arena, "{f}", .{&select})));
            }
        }
    }.run);
}

test "sql_select: mistakes in a join are refused at the place where sqlite3 refuses them" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3) !void {
            const sources = [_][]const u8{
                "(SELECT 1",                 "(SELECT 1;)",              "(SELECT 1) NOT INDEXED",      "(SELECT 1) AS z(a)",
                "a LEFT b",                  "a LEFT b c",               "a LEFT b JOIN b",             "a FULL",
                "a OUTER JOIN b",            "a INNER OUTER JOIN b",     "a NATURAL  OUTER JOIN b",     "a LEFT /**/ CROSS JOIN b",
                "a NATURAL \"LEFT\" JOIN b", "a INNER indexed JOIN (b)", "a FULL \n x INNER JOIN b",    "a LEFT OUTER LEFT LEFT JOIN b",
                "a OUTER JOIN 1",            "a OUTER JOIN",             "a OUTER JOIN select",         "a OUTER JOIN ^",
                "a LEFT ^ JOIN b",           "a x y JOIN b",             "a,",                          ", a",
                "a, , b",                    "a JOIN WHERE 1",           "a JOIN JOIN b",               "a ON 1",
                "a USING (k), b",            "(a ON 1)",                 "(a, b) ON 1",                 "(a, b) c USING (k)",
                "a, (b ON 1)",               "a JOIN b ON",              "a JOIN b ON 1 ON 1",          "a JOIN b ON 1 USING (k)",
                "a JOIN b USING k",          "a JOIN b USING ()",        "a JOIN b USING (b.k)",        "a JOIN b USING (k",
                "a JOIN b USING (k,)",       "()",                       "(a",                          "(a,)",
                "(a WHERE 1)",               "a, b)",                    "(a) NOT INDEXED",             "(a, b) INDEXED BY i",
                "(a) over (b)",              "(a, b) filter (c)",        "a LEFT window x AS (JOIN b)", "a WHERE 1, b",
                "a JOIN b ON 1 AS c",        "a JOIN b USING (k) AS c",  "a JOIN (b JOIN) ON 1",        "a JOIN b ON (1",
            };
            // These are refused after the tables were looked up, so the grammar is not the reason.
            const needless = [_][]const u8{ "a NATURAL JOIN b ON 1", "a NATURAL JOIN b USING (k)", "a NATURAL LEFT JOIN (b, t) ON 1", "a, (a c NATURAL JOIN b ON 1)" };
            var all: [sources.len + needless.len][]const u8 = undefined;
            for (sources ++ needless, &all) |from, *source| source.* = try std.fmt.allocPrint(arena, "SELECT 1 FROM {s}", .{from});
            var seen: Seen = .{};
            try compare(arena, space, sqlite3, &all, &seen);
            try testing.expectEqualDeep(Seen{ .ungrammatical = sources.len, .refused = needless.len }, seen);
        }
    }.run);
}

test "sql_select: joins in parentheses are too deep where they are for sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3) !void {
            if (try isOld(space, sqlite3)) return;
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}", .{log.written()});
            var sources: [2][]const u8 = undefined;
            for (&sources, [_]usize{ 999, 1000 }) |*source, depth| {
                var out: Io.Writer.Allocating = .init(arena);
                try out.writer.writeAll("SELECT 1 FROM ");
                try out.writer.splatBytesAll("a JOIN (", depth);
                try out.writer.writeAll("a JOIN a b");
                try out.writer.splatByteAll(')', depth);
                source.* = out.written();
            }
            // With a number of columns, there would be one more subquery around each.
            const answers = try statements.run(arena, space, sqlite3, ":memory:", &.{
                .{ .sql = setup[3], .columns = 0 }, .{ .sql = sources[0], .columns = 0 }, .{ .sql = sources[1], .columns = 0 },
            }, &log.writer);
            // The other one has more tables than sqlite3 takes, but it is not too deep.
            try testing.expect(std.mem.find(u8, answers[1].refusal orelse return error.NotRefused, "nested too deep") == null);
            try testing.expect(try Reading.of(arena, sources[0]) == .written);
            try testing.expectEqualStrings("VIEWs and/or subqueries nested too deep", reasonOf(answers[2].refusal orelse return error.NotRefused));
            try testing.expect(try Reading.of(arena, sources[1]) == .too_deep);
        }
    }.run);
}

/// Makes statements on the table `t`, or on joins of `a` and `b`, as a list of tokens. If `damage` is not called, sqlite3 answers all of them
/// that are on `t`.
const Generator = struct {
    arena: Allocator,
    random: std.Random,
    tokens: std.ArrayList([]const u8) = .empty,
    /// The name of the table where a column is used.
    table: []const u8 = "t",

    /// How a name is written after `AS`, how it is used elsewhere, and whether it needs the `AS`.
    /// After a `(`, an unquoted `with` would start a subquery.
    const Alias = struct { []const u8, []const u8, bool };
    const aliases = [_]Alias{
        .{ "x", "X", false },           .{ "\"y z\"", "[y z]", false },  .{ "'q'", "q", false },
        .{ "offset", "offset", false }, .{ "over", "over", false },      .{ "filter", "filter", false },
        .{ "window", "window", false }, .{ "End", "end", false },        .{ "`d\"e`", "\"d\"\"e\"", false },
        .{ "nulls", "nulls", false },   .{ "desc", "desc", false },      .{ "with", "\"with\"", false },
        .{ "left", "left", true },      .{ "indexed", "indexed", true }, .{ "like", "like", true },
        .{ "列", "列", false },
    };
    const constants = [_][]const u8{ "0", "1", "2.5", "'x'", "NULL", "x'00'", "TRUE", "'10'" };
    const infix = [_][]const u8{ "=", "<>", "<", ">=", "+", "-", "*", "||", "AND", "OR", "IS", "IS NOT", "LIKE", "NOT LIKE" };

    fn statement(self: *Generator) !void {
        const has_table = self.chance(9, 10);
        const table_alias: ?Alias = if (has_table and self.chance(1, 3)) self.anyAlias() else null;
        self.table = if (table_alias) |alias| alias[1] else "t";
        const is_grouped = has_table and self.chance(1, 3);

        try self.add("SELECT");
        if (self.chance(1, 4)) try self.add(self.pick(&.{ "DISTINCT", "ALL", "distinct" }));
        var used: std.ArrayList(Alias) = .empty;
        for (0..self.random.intRangeAtMost(usize, 1, 3)) |i| {
            if (i > 0) try self.add(",");
            if (has_table and !is_grouped and self.chance(1, 5)) {
                if (self.random.boolean()) {
                    try self.add(self.table);
                    try self.add(".");
                }
                try self.add("*");
                continue;
            }
            if (is_grouped and self.random.boolean()) try self.aggregate() else try self.expression(self.random.uintLessThan(usize, 3), has_table);
            if (self.random.boolean()) continue;
            const alias = self.anyAlias();
            try self.addAlias(alias);
            try used.append(self.arena, alias);
        }
        if (has_table) {
            try self.add("FROM");
            if (self.chance(1, 5)) for ([_][]const u8{ "main", "." }) |token| try self.add(token);
            try self.add(self.pick(&.{ "t", "T", "\"t\"", "[t]", "'t'" }));
            if (table_alias) |alias| try self.addAlias(alias);
            switch (self.random.uintLessThan(u8, 6)) {
                0 => for ([_][]const u8{ "NOT", "INDEXED" }) |token| try self.add(token),
                1 => for ([_][]const u8{ "INDEXED", "BY", "i" }) |token| try self.add(token),
                else => {},
            }
        }
        if (self.chance(1, 3)) {
            try self.add("WHERE");
            try self.expression(2, has_table);
        }
        if (is_grouped) {
            for ([_][]const u8{ "GROUP", "BY" }) |token| try self.add(token);
            for (0..self.random.intRangeAtMost(usize, 1, 2)) |i| {
                if (i > 0) try self.add(",");
                try self.term();
            }
            if (self.random.boolean()) {
                try self.add("HAVING");
                try self.aggregate();
                try self.add(self.pick(&infix));
                try self.expression(1, true);
            }
        }
        if (self.random.boolean()) {
            for ([_][]const u8{ "ORDER", "BY" }) |token| try self.add(token);
            for (0..self.random.intRangeAtMost(usize, 1, 3)) |i| {
                if (i > 0) try self.add(",");
                if (used.items.len > 0 and self.random.boolean()) {
                    try self.add(used.items[self.random.uintLessThan(usize, used.items.len)][1]);
                } else if (has_table and self.chance(4, 5)) try self.term() else try self.add("1");
                try self.add(self.pick(&.{ "", "", "ASC", "DESC", "desc" }));
                if (self.chance(1, 3)) for ([_][]const u8{ "NULLS", self.pick(&.{ "FIRST", "LAST" }) }) |token| try self.add(token);
            }
        }
        if (self.random.boolean()) {
            try self.add("LIMIT");
            try self.count();
            if (self.random.boolean()) {
                try self.add(self.pick(&.{ ",", "OFFSET" }));
                try self.count();
            }
        }
    }

    /// A value that is not a plain number, which would mean a column of the result in `ORDER BY` and `GROUP BY`.
    fn term(self: *Generator) !void {
        try self.column();
        switch (self.random.uintLessThan(u8, 4)) {
            0 => for ([_][]const u8{ "COLLATE", "nocase" }) |token| try self.add(token),
            1 => for ([_][]const u8{ self.pick(&infix), self.pick(&constants) }) |token| try self.add(token),
            else => {},
        }
    }

    /// The number of rows for `LIMIT` and `OFFSET`.
    fn count(self: *Generator) !void {
        const tokens: []const []const u8 = switch (self.random.uintLessThan(u8, 8)) {
            0 => &.{ "-", "1" },
            1 => &.{ "1", "+", "1" },
            2 => &.{ "(", "2", ")" },
            3 => &.{"'3'"},
            4 => &.{ "abs", "(", "-", "2", ")" },
            else => &.{self.pick(&.{ "0", "1", "2", "3", "5" })},
        };
        for (tokens) |token| try self.add(token);
    }

    fn aggregate(self: *Generator) !void {
        if (self.chance(1, 3)) {
            for ([_][]const u8{ "count", "(", "*", ")" }) |token| try self.add(token);
            return;
        }
        try self.add(self.pick(&.{ "count", "max", "MIN", "total" }));
        try self.add("(");
        if (self.chance(1, 3)) try self.add("DISTINCT");
        try self.column();
        try self.add(")");
    }

    fn column(self: *Generator) !void {
        if (self.chance(1, 3)) {
            try self.add(self.table);
            try self.add(".");
        }
        try self.add(self.pick(&.{ "a", "b", "c", "\"b\"", "[c]" }));
    }

    fn expression(self: *Generator, depth: usize, has_table: bool) Allocator.Error!void {
        if (depth == 0) return if (has_table and self.chance(3, 4)) self.column() else self.add(self.pick(&constants));
        switch (self.random.uintLessThan(u8, 10)) {
            0...4 => {
                try self.expression(depth - 1, has_table);
                try self.add(self.pick(&infix));
                try self.expression(depth - 1, has_table);
            },
            5 => {
                try self.add(self.pick(&.{ "NOT", "-", "~" }));
                try self.expression(depth - 1, has_table);
            },
            6 => {
                try self.add("(");
                try self.expression(depth - 1, has_table);
                try self.add(")");
            },
            7 => {
                for ([_][]const u8{ "typeof", "(" }) |token| try self.add(token);
                try self.expression(depth - 1, has_table);
                try self.add(")");
            },
            8 => {
                for ([_][]const u8{ "CASE", "WHEN" }) |token| try self.add(token);
                try self.expression(depth - 1, has_table);
                try self.add("THEN");
                try self.expression(depth - 1, has_table);
                try self.add("END");
            },
            else => {
                try self.expression(depth - 1, has_table);
                for ([_][]const u8{ "BETWEEN", "0", "AND", "5" }) |token| try self.add(token);
            },
        }
    }

    /// Makes a statement on a join. sqlite3 refuses some of them, such as those where a column of a `USING` is in two places.
    fn joined(self: *Generator, allows_right: bool) !void {
        const from_start = self.tokens.items.len;
        var names: std.ArrayList([]const u8) = .empty;
        var alias_count: usize = 0;
        try self.sources(&names, &alias_count, 2, allows_right);
        const from = try self.arena.dupe([]const u8, self.tokens.items[from_start..]);
        self.tokens.shrinkRetainingCapacity(from_start);

        try self.add("SELECT");
        for (0..self.random.intRangeAtMost(usize, 1, 4)) |i| {
            if (i > 0) try self.add(",");
            try self.joinedColumn(names.items);
        }
        try self.add("FROM");
        for (from) |token| try self.add(token);
        if (self.chance(1, 4)) {
            try self.add("WHERE");
            try self.joinCondition(names.items);
        }
        for ([_][]const u8{ "LIMIT", "40" }) |token| try self.add(token);
    }

    /// Writes two or three items of a `FROM`, and appends the names that can be used for their columns to `names`.
    fn sources(self: *Generator, names: *std.ArrayList([]const u8), alias_count: *usize, depth: usize, allows_right: bool) Allocator.Error!void {
        for (0..self.random.intRangeAtMost(usize, 2, 3)) |i| {
            var is_natural = false;
            if (i > 0) {
                const operators = [_][]const u8{ ",", "JOIN", "INNER JOIN", "CROSS JOIN", "LEFT JOIN", "left OUTER JOIN", "OUTER LEFT JOIN", "RIGHT JOIN", "RIGHT OUTER JOIN", "FULL JOIN", "full outer JOIN", "LEFT RIGHT JOIN" };
                const operator = self.random.uintLessThan(usize, if (allows_right) operators.len else 7);
                is_natural = operator > 0 and self.chance(1, 12);
                if (is_natural) try self.add("NATURAL");
                var words = std.mem.tokenizeScalar(u8, operators[operator], ' ');
                while (words.next()) |word| try self.add(word);
            }
            var needs_name = true;
            if (depth > 0 and self.chance(1, 3)) {
                try self.add("(");
                // What is outside cannot be used inside.
                var inner: std.ArrayList([]const u8) = .empty;
                try self.sources(&inner, alias_count, depth - 1, allows_right);
                try self.add(")");
                needs_name = self.random.boolean();
                if (!needs_name) try names.appendSlice(self.arena, inner.items);
            } else {
                const has_parentheses = self.chance(1, 5);
                if (has_parentheses) try self.add("(");
                try self.add(self.pick(&.{ "a", "b", "A", "\"b\"" }));
                if (has_parentheses) {
                    if (self.random.boolean()) try self.add("hidden");
                    try self.add(")");
                }
            }
            if (needs_name) {
                const name = try std.fmt.allocPrint(self.arena, "s{d}", .{alias_count.*});
                alias_count.* += 1;
                if (self.random.boolean()) try self.add("AS");
                try self.add(name);
                try names.append(self.arena, name);
            }
            if (i == 0 or is_natural) continue;
            switch (self.random.uintLessThan(u8, 12)) {
                0, 1 => {},
                2 => for ([_][]const u8{ "USING", "(", self.pick(&.{ "k", "id" }), ")" }) |token| try self.add(token),
                3 => for ([_][]const u8{ "USING", "(", "id", ",", "k", ")" }) |token| try self.add(token),
                else => {
                    try self.add("ON");
                    try self.joinCondition(names.items);
                },
            }
        }
    }

    fn joinCondition(self: *Generator, names: []const []const u8) !void {
        for (0..self.random.intRangeAtMost(usize, 1, 2)) |i| {
            if (i > 0) try self.add(self.pick(&.{ "AND", "OR" }));
            try self.joinedColumn(names);
            try self.add(self.pick(&.{ "=", "=", "=", "<", "IS" }));
            try self.joinedColumn(names);
        }
    }

    fn joinedColumn(self: *Generator, names: []const []const u8) !void {
        for ([_][]const u8{ self.pick(names), ".", self.pick(&.{ "id", "k" }) }) |token| try self.add(token);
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

    fn text(self: *Generator) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        // Something comes before every token, because two signs without a blank would start a comment, and a `.` at the start of
        // a line a command.
        for (self.tokens.items) |token| {
            try out.appendSlice(self.arena, self.pick(&.{ " ", " ", " ", "  ", "\t", "/**/", " /* , ( ' */ " }));
            try out.appendSlice(self.arena, token);
        }
        return out.items;
    }

    fn addAlias(self: *Generator, alias: Alias) !void {
        if (alias[2] or self.random.boolean()) try self.add("AS");
        try self.add(alias[0]);
    }

    fn anyAlias(self: *Generator) Alias {
        return aliases[self.random.uintLessThan(usize, aliases.len)];
    }

    fn chance(self: *Generator, numerator: u8, denominator: u8) bool {
        return self.random.uintLessThan(u8, denominator) < numerator;
    }

    fn add(self: *Generator, token: []const u8) Allocator.Error!void {
        if (token.len > 0) try self.tokens.append(self.arena, token);
    }

    fn pick(self: *Generator, from: []const []const u8) []const u8 {
        return from[self.random.uintLessThan(usize, from.len)];
    }
};

/// Compares random statements of all seeds. Returns what came up.
fn compareRandom(space: Workspace, sqlite3: oracle.Sqlite3, per_seed: usize, kind: enum { one_table, join }, is_damaged: bool) !Seen {
    const allows_right = kind == .join and !try isOld(space, sqlite3);
    var seen: Seen = .{};
    for (0..seeds.count) |seed| {
        errdefer std.debug.print("seed: {d}\n", .{seed});
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var prng: std.Random.DefaultPrng = .init(seed);
        const sources = try arena.alloc([]const u8, per_seed);
        for (sources) |*source| {
            var generator: Generator = .{ .arena = arena, .random = prng.random() };
            switch (kind) {
                .one_table => try generator.statement(),
                .join => try generator.joined(allows_right),
            }
            if (is_damaged) try generator.damage();
            source.* = try generator.text();
        }
        try compare(arena, space, sqlite3, sources, &seen);
    }
    errdefer std.debug.print("{any}\n", .{seen});
    return seen;
}

test "sql_select: random statements have the same rows after they are written" {
    try forEach(struct {
        fn run(_: Allocator, space: Workspace, sqlite3: oracle.Sqlite3) !void {
            const seen = try compareRandom(space, sqlite3, 100, .one_table, false);
            try testing.expectEqualDeep(Seen{ .answered = 100 * seeds.count }, seen);
        }
    }.run);
}

test "sql_select: random statements with a mistake are read only if sqlite3 reads them" {
    try forEach(struct {
        fn run(_: Allocator, space: Workspace, sqlite3: oracle.Sqlite3) !void {
            const seen = try compareRandom(space, sqlite3, 200, .one_table, true);
            errdefer std.debug.print("{any}\n", .{seen});
            try testing.expect(seen.ungrammatical > 200 * seeds.count / 3);
            // The comparison means little if few of them have an answer.
            try testing.expect(seen.answered > 200 * seeds.count / 20);
            try testing.expect(seen.refused > 0);
            try testing.expect(seen.unsupported < 200 * seeds.count / 20);
        }
    }.run);
}

test "sql_select: random joins have the same rows after they are written" {
    try forEach(struct {
        fn run(_: Allocator, space: Workspace, sqlite3: oracle.Sqlite3) !void {
            const seen = try compareRandom(space, sqlite3, 100, .join, false);
            errdefer std.debug.print("{any}\n", .{seen});
            try testing.expectEqual(100 * seeds.count, seen.answered + seen.refused);
            try testing.expect(seen.answered > 100 * seeds.count / 2);
        }
    }.run);
}

test "sql_select: random joins with a mistake are read only if sqlite3 reads them" {
    try forEach(struct {
        fn run(_: Allocator, space: Workspace, sqlite3: oracle.Sqlite3) !void {
            const seen = try compareRandom(space, sqlite3, 200, .join, true);
            errdefer std.debug.print("{any}\n", .{seen});
            try testing.expect(seen.ungrammatical > 200 * seeds.count / 3);
            try testing.expect(seen.answered > 200 * seeds.count / 20);
            try testing.expect(seen.refused > 0);
            try testing.expect(seen.unsupported < 200 * seeds.count / 20);
        }
    }.run);
}
