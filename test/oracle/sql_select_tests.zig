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

/// The table that every statement can use.
const setup = [_][]const u8{
    "CREATE TABLE t(a INTEGER PRIMARY KEY, b TEXT, c)",
    "CREATE INDEX i ON t(b)",
    "INSERT INTO t VALUES (1, 'x', 5), (2, 'Y', NULL), (3, NULL, 2.5), (4, 'x', 'z'), (5, 'y', 5), (6, 'X', x'00'), (7, '10', -1)",
};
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
    too_deep,
    unsupported,

    fn of(arena: Allocator, source: []const u8) !Reading {
        var reader: sql_select.Reader = .init(arena, source);
        const select = reader.next() catch |err| switch (err) {
            // No source here has such a number.
            error.OutOfMemory, error.VariableOutOfRange => |e| return e,
            error.TooDeep => return .too_deep,
            error.Unsupported => return .unsupported,
            error.Syntax, error.Unreadable => {
                const span = reader.refused.?;
                const text = source[span.start..span.end];
                if (err == error.Unreadable) return .{ .ungrammatical = try std.fmt.allocPrint(arena, "unrecognized token: \"{s}\"", .{text}) };
                // Two clauses that do not go together. sqlite3 reads on, and does not say where they are.
                for ([_][]const u8{ "ON", "USING", "UNION", "EXCEPT", "INTERSECT" }) |word| {
                    if (std.ascii.eqlIgnoreCase(text, word)) return .{ .ungrammatical = null };
                }
                // At the end, sqlite3 finds the `;` that `statements.run` adds.
                return .{ .ungrammatical = try std.fmt.allocPrint(arena, "near \"{s}\": syntax error", .{if (text.len == 0) ";" else text}) };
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
                .all => select.table != null,
                .all_of => |name| if (select.table) |table| std.ascii.eqlIgnoreCase(name, table.alias orelse table.name) else false,
            };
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
            .ungrammatical, .too_deep => try list.append(arena, .{ .sql = source, .columns = 0 }),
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
                if (message) |expected| try testing.expectEqualStrings(expected, text);
                seen.ungrammatical += 1;
            },
            .too_deep => {
                try testing.expect(std.mem.startsWith(u8, reason orelse return error.NotRefused, "Expression tree is too large"));
                seen.refused += 1;
            },
            .unsupported => unreachable, // It was skipped above.
        }
    }
}

/// The reason in a message of sqlite3, without the line number before it and the SQL after it.
fn reasonOf(message: []const u8) []const u8 {
    const line = message[0 .. std.mem.findScalar(u8, message, '\n') orelse message.len];
    return (std.mem.cut(u8, line, ": ") orelse return line)[1];
}

fn isAboutGrammar(reason: []const u8) bool {
    for ([_][]const u8{ "syntax error", "unrecognized token", "incomplete input", "a JOIN clause is required before ", " clause should come after " }) |part| {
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

/// The output of sqlite3 for `sql`, with the names of the columns.
fn output(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, sql: []const u8) ![]const u8 {
    const result = try sqlite3.run(space, ":memory:", &.{ setup[0], setup[1], setup[2], ".headers on", sql }, .{});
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
                "SELECT a FROM t OFFSET 1",           "SELECT 1,;",                       "SELECT;",                          "SELECT",
                "SELECT a, FROM t",                   "FROM t",                           "foo",                              "SELECT DISTINCT ALL 1",
                "SELECT 1 x y",                       "SELECT 1 left",                    "SELECT * x FROM t",                "SELECT main.t.* FROM t",
                "SELECT cast.* FROM t AS cast",       "SELECT 1 )",                       "SELECT (1",                        "SELECT (1) over (x)",
                "SELECT (1) over x",                  "SELECT 1 over x",                  "SELECT 1 THEN 2",                  "SELECT 1 ESCAPE 2",
                "SELECT CASE 1 END",                  "SELECT abs(1 AS x)",               "SELECT CAST(1) x",                 "SELECT 1 FROM WHERE 1",
                "SELECT 1 FROM main.t.a",             "SELECT 1 FROM t ON 1",             "SELECT 1 FROM t USING (a)",        "SELECT 1 FROM t NOT x",
                "SELECT 1 FROM t INDEXED i",          "SELECT 1 FROM t NOT INDEXED x",    "SELECT 1 FROM t WHERE",            "SELECT 1 FROM t WHERE 1 x",
                "SELECT 1 FROM t GROUP a",            "SELECT 1 FROM t GROUP BY",         "SELECT 1 FROM t GROUP BY a DESC",  "SELECT 1 FROM t HAVING 1 GROUP BY a",
                "SELECT 1 FROM t ORDER BY a FIRST",   "SELECT 1 FROM t ORDER BY NULLS",   "SELECT 1 FROM t ORDER BY a NULLS", "SELECT 1 FROM t LIMIT 1 ORDER BY a",
                "SELECT 1 LIMIT 1, 2 OFFSET 3",       "SELECT 1 LIMIT 1, 2, 3",           "SELECT 1 LIMIT ALL",               "SELECT 1 OFFSET 0 LIMIT 1",
                "SELECT 1 ORDER BY 1 UNION SELECT 2", "SELECT 1 LIMIT 1 EXCEPT SELECT 2", "SELECT 1 ^ 2",                     "SELECT 12ab FROM t",
                "SELECT 1 FROM t WHERE (1 ! 2)",      "SELECT 1 ) ^",                     "SELECT 1 THEN ^",                  "SELECT 1, window \"b\" AS c",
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
                "SELECT 1 FROM t, t u",                                   "SELECT 1 FROM t JOIN t u",                 "SELECT 1 FROM t LEFT JOIN t u ON 1",
                "SELECT 1 FROM (SELECT 2)",                               "SELECT 1 FROM (t)",                        "SELECT 1 FROM json_each('[]')",
                "SELECT (SELECT 1)",                                      "SELECT 1 WHERE EXISTS (SELECT 1)",         "SELECT 1 FROM t WHERE a IN (SELECT 2)",
                "WITH x AS (SELECT 1) SELECT 2",                          "SELECT 1 UNION SELECT 2",                  "SELECT 1 EXCEPT SELECT 2 ORDER BY 1",
                "SELECT 1 INTERSECT SELECT 2",                            "SELECT 1 UNION ALL SELECT 2",              "SELECT count(*) OVER () FROM t",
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

/// Makes statements on the table `t`, as a list of tokens. If `damage` is not called, sqlite3 answers all of them.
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
fn compareRandom(space: Workspace, sqlite3: oracle.Sqlite3, per_seed: usize, is_damaged: bool) !Seen {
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
            try generator.statement();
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
            const seen = try compareRandom(space, sqlite3, 100, false);
            try testing.expectEqualDeep(Seen{ .answered = 100 * seeds.count }, seen);
        }
    }.run);
}

test "sql_select: random statements with a mistake are read only if sqlite3 reads them" {
    try forEach(struct {
        fn run(_: Allocator, space: Workspace, sqlite3: oracle.Sqlite3) !void {
            const seen = try compareRandom(space, sqlite3, 200, true);
            errdefer std.debug.print("{any}\n", .{seen});
            try testing.expect(seen.ungrammatical > 200 * seeds.count / 3);
            // The comparison means little if few of them have an answer.
            try testing.expect(seen.answered > 200 * seeds.count / 20);
            try testing.expect(seen.refused > 0);
            try testing.expect(seen.unsupported < 200 * seeds.count / 20);
        }
    }.run);
}
