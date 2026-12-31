//! Tests that compare what `azito.resolve` finds for the names in a statement with what the real sqlite3 does.
//!
//! sqlite3 cannot be asked what a name stands for. Instead, every table has a copy with the same rows, whose columns are
//! called `c0`, `c1`, and so on. sqlite3 answers the source on the table, and the statement that azito resolved on the copy.
//! No name that a source uses exists there, so a name that azito takes for something else gives other rows.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;
const azito = @import("azito");
const oracle = @import("sqlite3.zig");
const seeds = @import("seeds.zig");
const statements = @import("statements.zig");
const Workspace = @import("workspace.zig").Workspace;
const Entry = azito.schema.Entry;
const Query = azito.resolve.Query;
const resolve = azito.resolve;
const sql_select = azito.sql_select;

const Table = struct {
    name: []const u8,
    /// Each has a name and what follows it in the definition.
    columns: []const [2][]const u8,
    options: []const u8 = "",
    /// In the form of `VALUES`.
    rows: []const u8,
};

const tables = [_]Table{
    .{
        .name = "t",
        .columns = &.{ .{ "i", "INTEGER PRIMARY KEY" }, .{ "a", "TEXT COLLATE nocase" }, .{ "b", "" }, .{ "C d", "REAL" }, .{ "É", "INT" } },
        .rows = "(1, 'x', 3, 1, 5), (2, 'Y', 2, 2.5, NULL), (3, 'X', 1, NULL, 7), (5, NULL, 'y', -1, 7), (9, 'z', x'00', 0, 1)",
    },
    // Each hides some of the names of the rowid.
    .{ .name = "u", .columns = &.{ .{ "rowid", "TEXT" }, .{ "oid", "INT" }, .{ "v", "" } }, .rows = "('r', 7, 1), ('q', 5, 2), ('R', 7, 'r')" },
    .{ .name = "all three", .columns = &.{ .{ "_ROWID_", "" }, .{ "Oid", "" }, .{ "rowid", "" }, .{ "a", "" } }, .rows = "(5, 6, 7, 8), (4, 3, 2, 1)" },
    .{ .name = "w", .columns = &.{ .{ "k", "TEXT" }, .{ "v", "" }, .{ "i", "INTEGER PRIMARY KEY" } }, .options = " WITHOUT ROWID", .rows = "('a', 2, 3), ('B', 1, 4)" },
    .{ .name = "x", .columns = &.{ .{ "oid", "INTEGER PRIMARY KEY" }, .{ "true", "INT" }, .{ "select", "TEXT COLLATE rtrim" } }, .options = " WITHOUT ROWID", .rows = "(1, 0, 'a'), (3, 2, 'a  ')" },
    // Not an alias of the rowid.
    .{ .name = "d", .columns = &.{ .{ "i", "INTEGER PRIMARY KEY DESC" }, .{ "false", "" }, .{ "x", "" } }, .rows = "(7, 1, 'a'), (6, 0, 'b'), (8, 1, 'A')" },
};

fn writeTables(arena: Allocator, list: *std.ArrayList(statements.Statement), entries: *std.ArrayList(Entry)) !void {
    for (&tables, 0..) |*table, number| {
        const sql = try definitionOf(arena, table, null);
        try entries.append(arena, .{
            .object = .{ .table = .{ .definition = (try azito.create_table.parse(arena, sql)).? } },
            .name = table.name,
            .table_name = table.name,
            .root_page = 2,
            .sql = sql,
        });
        for ([_][]const u8{
            sql,
            try definitionOf(arena, table, number),
            try std.fmt.allocPrint(arena, "INSERT INTO \"{s}\" VALUES {s}", .{ table.name, table.rows }),
            try std.fmt.allocPrint(arena, "INSERT INTO copy{d} VALUES {s}", .{ number, table.rows }),
        }) |statement| try list.append(arena, .{ .sql = statement, .columns = 0 });
    }
}

/// The definition of the table, or with a number, that of its copy.
fn definitionOf(arena: Allocator, table: *const Table, copy: ?usize) ![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    if (copy) |number| try out.writer.print("CREATE TABLE copy{d}(", .{number}) else try out.writer.print("CREATE TABLE \"{s}\"(", .{table.name});
    for (table.columns, 0..) |column, i| {
        if (i > 0) try out.writer.writeAll(", ");
        if (copy != null) try out.writer.print("c{d} {s}", .{ i, column[1] }) else try out.writer.print("\"{s}\" {s}", .{ column[0], column[1] });
    }
    try out.writer.print("){s}", .{table.options});
    return out.written();
}

/// Writes the statement for the copy of its table.
fn writeQuery(out: *Io.Writer, query: *const Query, entries: []const Entry) !void {
    try out.writeAll(if (query.is_distinct) "SELECT DISTINCT " else "SELECT ");
    for (query.columns, 0..) |*column, i| try out.print("{s}{f}", .{ if (i == 0) "" else ", ", &column.expression });
    if (query.table) |table| {
        const number = for (entries, 0..) |*entry, i| {
            if (entry == table.entry) break i;
        } else return error.UnknownEntry;
        try out.print(" FROM copy{d}", .{number});
    }
    if (query.where) |*where| try out.print(" WHERE {f}", .{where});
    for (query.group_by, 0..) |*term, i| {
        try out.writeAll(if (i == 0) " GROUP BY " else ", ");
        try writeTerm(out, term);
    }
    if (query.having) |*having| try out.print(" HAVING {f}", .{having});
    for (query.order_by, 0..) |*term, i| {
        try out.writeAll(if (i == 0) " ORDER BY " else ", ");
        try writeTerm(out, &term.expression);
        try out.print(" {s} NULLS {s}", .{ if (term.is_descending) "DESC" else "ASC", if (term.nulls == .first) "FIRST" else "LAST" });
    }
    if (query.limit) |*limit| {
        try out.print(" LIMIT {f}", .{&limit.count});
        if (limit.offset) |*offset| try out.print(" OFFSET {f}", .{offset});
    }
}

/// A number would mean a column of the result there, but in a resolved statement it is a constant, which puts nothing in order.
fn writeTerm(out: *Io.Writer, term: *const resolve.Expression) !void {
    var inner = term;
    while (true) switch (inner.*) {
        .collate => |collate| inner = collate.operand,
        .unary => |unary| inner = unary.operand,
        .name => inner = if (inner.name == .alias) inner.name.alias else return term.format(out),
        .number => return out.writeAll("NULL"),
        else => return term.format(out),
    };
}

/// How many times each kind of result came up.
const Seen = struct {
    /// Both statements gave the same rows.
    answered: usize = 0,
    /// Both refused it for the same reason.
    refused: usize = 0,
    /// Nothing has a name in double quotes, so what sqlite3 does depends on how it was built.
    excluded: usize = 0,
};

/// Compares every one of `sources`.
fn compare(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, sources: []const []const u8, seen: *Seen) !void {
    var log: Io.Writer.Allocating = .init(arena);
    errdefer std.debug.print("{s}", .{log.written()});
    var list: std.ArrayList(statements.Statement) = .empty;
    var entries: std.ArrayList(Entry) = .empty;
    try writeTables(arena, &list, &entries);
    const setup_len = list.items.len;

    const Outcome = union(enum) { written: []const u8, refused: resolve.Error };
    const outcomes = try arena.alloc(Outcome, sources.len);
    for (sources, outcomes, 0..) |source, *outcome, i| {
        errdefer std.debug.print("source: {s}\n", .{source});
        var reader: sql_select.Reader = .init(arena, source);
        const select = (try reader.next()).?;
        if (resolve.resolve(arena, &select, entries.items)) |query| {
            var out: Io.Writer.Allocating = .init(arena);
            try writeQuery(&out.writer, &query, entries.items);
            outcome.* = .{ .written = out.written() };
            for ([_][]const u8{ source, out.written() }) |sql| try list.append(arena, .{ .sql = sql, .columns = query.columns.len });
        } else |err| {
            if (err == error.OutOfMemory) return err;
            outcome.* = .{ .refused = err };
            // The number of columns is not known, so keep the rows from coming out if sqlite3 answers it after all.
            try list.append(arena, .{ .sql = try std.fmt.allocPrint(arena, "CREATE TEMP TABLE answer{d} AS {s}", .{ i, source }), .columns = 0 });
        }
    }

    const answers = try statements.run(arena, space, sqlite3, ":memory:", list.items, &log.writer);
    for (answers[0..setup_len]) |answer| try testing.expectEqual(null, answer.refusal);
    var rest = answers[setup_len..];
    for (sources, outcomes) |source, outcome| {
        const answer = rest[0];
        rest = rest[1..];
        errdefer std.debug.print("source: {s}\nsqlite3: {any} {?s}\n", .{ source, answer.rows, answer.refusal });
        switch (outcome) {
            .written => |written| {
                const answer_to_written = rest[0];
                rest = rest[1..];
                errdefer std.debug.print("azito: {s}\nafter azito: {any} {?s}\n", .{ written, answer_to_written.rows, answer_to_written.refusal });
                try testing.expectEqual(null, answer.refusal);
                try testing.expectEqual(null, answer_to_written.refusal);
                try testing.expectEqualDeep(answer.rows, answer_to_written.rows);
                seen.answered += 1;
            },
            .refused => |err| {
                errdefer std.debug.print("azito: {t}\n", .{err});
                const message = answer.refusal orelse {
                    try testing.expectEqual(error.UnknownColumn, err);
                    try testing.expect(std.mem.findScalar(u8, source, '"') != null);
                    seen.excluded += 1;
                    continue;
                };
                const has_reason = for (reasonsOf(err)) |reason| {
                    if (std.mem.find(u8, message, reason) != null) break true;
                } else false;
                try testing.expect(has_reason);
                seen.refused += 1;
            },
        }
    }
}

/// What sqlite3 can say where azito gives `err`.
fn reasonsOf(err: resolve.Error) []const []const u8 {
    return switch (err) {
        error.UnknownTable => &.{"no such table: "},
        error.MissingTable => &.{"no tables specified"},
        error.UnknownIndex => &.{"no such index: "},
        error.UnknownColumn => &.{"no such column: "},
        error.MisusedAlias => &.{ "misuse of aliased aggregate ", "misuse of aggregate: ", "aggregate functions are not allowed in the GROUP BY clause" },
        error.MisusedAggregate => &.{ "misuse of aggregate function ", "aggregate functions are not allowed in the GROUP BY clause" },
        error.MisusedHaving => &.{"HAVING clause on a non-aggregate query"},
        error.OutOfRange => &.{ " ORDER BY term out of range - should be between 1 and ", " GROUP BY term out of range - should be between 1 and " },
        error.TooManyColumns => &.{ "too many columns in result set", "too many terms in ORDER BY clause", "too many terms in GROUP BY clause" },
        error.StatementTooLarge, error.Unsupported, error.OutOfMemory => &.{},
    };
}

/// Runs `function` with each sqlite3. `is_old` tells whether it is older than the one that azito follows.
fn forEach(comptime function: fn (Allocator, Workspace, oracle.Sqlite3, is_old: bool) anyerror!void) !void {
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

test "resolve: well-known differences have the answers of sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            const answered = [_][]const u8{
                "SELECT rowid, oid, _rowid_ FROM u",
                "SELECT rowid, OID, _rowid_, a FROM \"all three\"",
                "SELECT rowid, i, * FROM t",
                "SELECT i, rowid FROM d ORDER BY rowid",
                "SELECT i + 1 AS i FROM t WHERE i = 1",
                "SELECT -i AS i FROM t ORDER BY i",
                "SELECT -i AS i FROM t ORDER BY i + 0",
                "SELECT -i AS i, count(*) FROM t GROUP BY i ORDER BY 1",
                "SELECT i AS z FROM t WHERE z = 1",
                "SELECT i AS z FROM t GROUP BY z HAVING z > 2",
                "SELECT x.i, main.X.a, x.* FROM t AS x",
                "SELECT *, -b AS b FROM t ORDER BY b",
                "SELECT -b AS b, * FROM t ORDER BY b",
                "SELECT i AS n, b AS n FROM t WHERE n > 2 ORDER BY n DESC",
                "SELECT i FROM t ORDER BY 1 + 0",
                "SELECT i FROM t ORDER BY -1.0, 2147483648, '2'",
                "SELECT a, i FROM t ORDER BY 1 COLLATE binary, - -2",
                "SELECT a AS n, i FROM t ORDER BY n COLLATE binary DESC, 2",
                "SELECT a, count(*) AS n FROM t GROUP BY 1 HAVING n > 0 ORDER BY abs(n), a",
                "SELECT count(*) AS n FROM t GROUP BY a ORDER BY max(n, 2)",
                "SELECT true, false, 2 IS true FROM t",
                "SELECT true, 2 IS true, 2 IS (true COLLATE nocase) FROM x",
                "SELECT true AS n, false FROM d WHERE 2 IS n",
                "SELECT i AS true FROM t WHERE true = 2",
                "SELECT v AS rowid FROM w WHERE rowid = 2",
                "SELECT a AS rowid FROM t WHERE rowid = 2",
                "SELECT i FROM t LIMIT true",
                "SELECT 1 AS n, 2 AS m WHERE n ORDER BY m",
                "SELECT i AS É FROM t WHERE É = 7",
                "SELECT i AS é FROM t WHERE É = 7 ORDER BY é DESC",
            };
            const refused = [_][]const u8{
                "SELECT rowid FROM w",                                  "SELECT w._rowid_ FROM w",                                  "SELECT rowid FROM x",
                "SELECT 1 AS a, a",                                     "SELECT 1 AS n, n FROM t",                                  "SELECT t.i FROM t AS x",
                "SELECT main.t.i FROM t AS x",                          "SELECT t.* FROM t AS x",                                   "SELECT temp.t.i FROM t",
                "SELECT i FROM t ORDER BY 2",                           "SELECT i FROM t ORDER BY -1",                              "SELECT i FROM t ORDER BY 0",
                "SELECT i FROM t GROUP BY 2",                           "SELECT * FROM t ORDER BY 1, 6",                            "SELECT i FROM t ORDER BY 0x2 COLLATE nocase",
                "SELECT i FROM t ORDER BY 2147483647",                  "SELECT i FROM t ORDER BY 0_2",                             "SELECT *",
                "SELECT t.*",                                           "SELECT nope FROM t",                                       "SELECT [nope] FROM t",
                "SELECT t.\"nope\" FROM t",                             "SELECT nope",                                              "SELECT 1 FROM nope",
                "SELECT 1 FROM temp.t",                                 "SELECT 1 FROM t INDEXED BY nope",                          "SELECT 1 AS n FROM t WHERE t.n",
                "SELECT i FROM t LIMIT i",                              "SELECT i AS n FROM t LIMIT 1 OFFSET n",
                "SELECT i AS é FROM t WHERE e = 1",
                "SELECT é FROM t",
                "SELECT [true] FROM t",                                 "SELECT t.true FROM t",                                     "SELECT count(*) AS n FROM t WHERE n",
                "SELECT 1 + count(*) AS n FROM t WHERE n GROUP BY a",   "SELECT count(*) AS n FROM t GROUP BY n",                   "SELECT count(*) AS n FROM t GROUP BY 1",
                "SELECT count(*) AS n FROM t GROUP BY i, n + 1",        "SELECT count(*) AS n FROM t GROUP BY i, 1 COLLATE nocase", "SELECT count(*) AS n FROM t ORDER BY max(n)",
                "SELECT count(*) AS n FROM t GROUP BY a HAVING sum(n)", "SELECT i FROM t ORDER BY nope",
            };
            var seen: Seen = .{};
            try compare(arena, space, sqlite3, &answered, &seen);
            try testing.expectEqualDeep(Seen{ .answered = answered.len }, seen);
            try compare(arena, space, sqlite3, &refused, &seen);
            try testing.expectEqualDeep(Seen{ .answered = answered.len, .refused = refused.len }, seen);
        }
    }.run);
}

test "resolve: every aggregate function is known as one" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            const calls = [_][]const u8{
                "avg(i)",           "count()",              "COUNT(*)",                 "count(DISTINCT i)",
                "group_concat(i)",  "group_concat(i, a)",   "json_group_array(i)",      "json_group_object(i, a)",
                "max(i)",           "Min(i)",               "sum(i)",                   "total(i)",
                "string_agg(i, a)", "jsonb_group_array(i)", "jsonb_group_object(i, a)",
            };
            // The last three came with later versions.
            for (calls[0..if (is_old) 12 else calls.len]) |call| {
                errdefer std.debug.print("call: {s}\n", .{call});
                var seen: Seen = .{};
                try compare(arena, space, sqlite3, &.{
                    try std.fmt.allocPrint(arena, "SELECT typeof({s}) AS n FROM t ORDER BY n", .{call}),
                    try std.fmt.allocPrint(arena, "SELECT typeof({s}) AS n FROM t WHERE n = 1", .{call}),
                    try std.fmt.allocPrint(arena, "SELECT typeof({s}) AS n FROM t GROUP BY n", .{call}),
                }, &seen);
                try testing.expectEqualDeep(Seen{ .answered = 1, .refused = 2 }, seen);
            }
            var seen: Seen = .{};
            try compare(arena, space, sqlite3, &.{ "SELECT max(i, 2) AS n FROM t WHERE n > 2 GROUP BY n", "SELECT abs(i) AS n FROM t WHERE n > 2 GROUP BY 1" }, &seen);
            try testing.expectEqualDeep(Seen{ .answered = 2 }, seen);
        }
    }.run);
}

test "resolve: an aggregate function is refused where sqlite3 refuses it while it looks up names" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            const refused = [_][]const u8{
                "SELECT i FROM t WHERE count(*) > 0",            "SELECT i FROM t WHERE count(*) OR 1", "SELECT 1 WHERE count(*)",               "SELECT sum(count(*)) FROM t",
                "SELECT sum(max(1, count(*))) FROM t",           "SELECT i FROM t LIMIT count(*)",      "SELECT i FROM t LIMIT 1 OFFSET max(1)", "SELECT count(*) FROM t ORDER BY sum(min(i))",
                "SELECT count(*) FROM t WHERE 1 OR sum(max(i))", "SELECT i FROM t GROUP BY count(*)",
            };
            const answered = [_][]const u8{ "SELECT count(*) FROM t WHERE count(*) OR 1", "SELECT i FROM t ORDER BY i, count(*) OR 1", "SELECT 1 ORDER BY count(*)", "SELECT max(1, count(*), max(i)) FROM t" };
            var seen: Seen = .{};
            try compare(arena, space, sqlite3, &refused, &seen);
            try compare(arena, space, sqlite3, &answered, &seen);
            try testing.expectEqualDeep(Seen{ .answered = answered.len, .refused = refused.len }, seen);
        }
    }.run);
}

test "resolve: names are looked up in the same parts of an expression" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions replace other parts with a number.
            if (is_old) return;
            const parts = [_][]const u8{
                "nope",                 "0",                         "00",                          "0x0",                                   "0_0",                      "0.0",                          "1",
                "-0",                   "+0",                        "'a'",                         "NULL",                                  "true",                     "abs(1)",                       "abs(nope)",
                "5 ISNULL",             "-(+5) IS NULL",             "5 NOTNULL",                   "(5 ISNULL) NOTNULL",                    "NULL ISNULL",              "nope IN ()",                   "abs(1) IN ()",
                "nope NOT IN ()",       "nope IN (1, 2)",            "nope IN (abs(1))",            "nope LIKE 1",                           "nope -> 1",                "nope ISNULL",                  "0 COLLATE nocase",
                "NOT 0",                "~0",                        "nope OR 0",                   "CAST(nope AS INT)",                     "'a' IS NOT NULL",          "NULL IS 5",                    "(0 AND nope) IS NULL",
                "nope BETWEEN 1 AND 2", "nope BETWEEN 1 AND abs(1)", "CASE nope WHEN 1 THEN 2 END", "CASE WHEN nope THEN 1 ELSE abs(1) END", "abs(nope) COLLATE nocase", "abs(1) COLLATE nocase + nope",
            };
            var sources: std.ArrayList([]const u8) = .empty;
            for (parts) |left| {
                try sources.append(arena, try std.fmt.allocPrint(arena, "SELECT ({s}) FROM t", .{left}));
                try sources.append(arena, try std.fmt.allocPrint(arena, "SELECT i FROM t ORDER BY ({s})", .{left}));
                for (parts) |right| try sources.append(arena, try std.fmt.allocPrint(arena, "SELECT ({s}) AND ({s}) FROM t", .{ left, right }));
            }
            var seen: Seen = .{};
            try compare(arena, space, sqlite3, sources.items, &seen);
            errdefer std.debug.print("{any}\n", .{seen});
            try testing.expect(seen.answered > 500);
            try testing.expect(seen.refused > 500);
            try testing.expectEqual(0, seen.excluded);
        }
    }.run);
}

/// The ways to write a name between quotes. In an expression, `'a'` is a name only before or after a dot.
const quotes: [4][2][]const u8 = .{ .{ "\"", "\"" }, .{ "`", "`" }, .{ "[", "]" }, .{ "'", "'" } };

test "resolve: every spelling of every name stands for the same column" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            var sources: std.ArrayList([]const u8) = .empty;
            for (&tables) |*table| {
                var names: std.ArrayList([]const u8) = .empty;
                for (table.columns) |column| try names.append(arena, column[0]);
                try names.appendSlice(arena, &.{ "rowid", "oid", "_rowid_", "alias" });
                for (names.items) |name| {
                    for ([_][]const u8{ try std.ascii.allocLowerString(arena, name), try std.ascii.allocUpperString(arena, name) }) |text| {
                        for ([_][]const u8{ "", "T.", "[t].", "main.\"T\".", "'MAIN'.'t'." }) |before| {
                            if (canBeBare(text)) try addForms(arena, &sources, table, before, text);
                            for (quotes) |quote| {
                                if (quote[0][0] == '\'' and before.len == 0) continue;
                                try addForms(arena, &sources, table, before, try std.mem.concat(arena, u8, &.{ quote[0], text, quote[1] }));
                            }
                        }
                    }
                }
            }
            var seen: Seen = .{};
            try compare(arena, space, sqlite3, sources.items, &seen);
            errdefer std.debug.print("{any}\n", .{seen});
            try testing.expect(seen.answered > 3000);
            try testing.expect(seen.refused > 1000);
        }

        /// Adds statements that use the name in every clause.
        fn addForms(arena: Allocator, sources: *std.ArrayList([]const u8), table: *const Table, before: []const u8, name: []const u8) !void {
            inline for (.{
                "SELECT {0s}{1s} FROM \"{2s}\" AS t",
                "SELECT 5 AS alias, * FROM \"{2s}\" t WHERE {0s}{1s} > 1 ORDER BY {0s}{1s} DESC",
                "SELECT count(*), 5 AS alias FROM \"{2s}\" t GROUP BY {0s}{1s} HAVING {0s}{1s} IS NOT 7",
            }) |form| try sources.append(arena, try std.fmt.allocPrint(arena, form, .{ before, name, table.name }));
        }
    }.run);
}

/// Whether a name can be written without quotes everywhere.
fn canBeBare(name: []const u8) bool {
    return std.mem.findScalar(u8, name, ' ') == null and !std.ascii.eqlIgnoreCase(name, "select");
}

/// Makes statements whose names are from the table, from the result, or from nowhere.
const Generator = struct {
    out: *Io.Writer,
    random: std.Random,
    table: *const Table,
    /// How the table is called where a column is used.
    table_name: []const u8,
    /// The aliases of the result, if they can be used.
    aliases: []const []const u8 = &.{},

    /// These are also names of columns, and none of them is an aggregate function.
    const plain_aliases = [_][]const u8{ "i", "a", "rowid", "oid", "true", "n", "c d", "X" };
    const aggregate_aliases = [_][]const u8{ "total", "count" };
    const operators = [_][]const u8{ "=", "<", ">=", "+", "-", "||", "AND", "OR", "IS", "IS NOT", "LIKE" };

    fn statement(self: *Generator, has_dropped_parts: bool) !void {
        const is_grouped = self.chance(1, 3);
        const constants: []const []const u8 = if (has_dropped_parts) &.{ "0", "1", "2.5", "'x'", "NULL", "TRUE", "false" } else &.{ "1", "2.5", "'x'", "TRUE" };
        try self.out.writeAll(if (self.chance(1, 5)) "SELECT DISTINCT " else "SELECT ");
        var buffer: [4][]const u8 = undefined;
        var plain: std.ArrayList([]const u8) = .initBuffer(&buffer);
        const count = self.random.intRangeAtMost(usize, 1, 3);
        var has_aggregate_alias: [aggregate_aliases.len]bool = @splat(false);
        for (0..count) |i| {
            if (i > 0) try self.out.writeAll(", ");
            if (!is_grouped and self.chance(1, 6)) {
                try self.out.writeAll("*");
            } else if (is_grouped and self.chance(1, 2)) {
                try self.out.writeAll("count(*)");
                const number = self.random.uintLessThan(usize, aggregate_aliases.len);
                has_aggregate_alias[number] = true;
                try self.alias(aggregate_aliases[number]);
            } else {
                try self.expression(self.random.uintAtMost(usize, 2), constants);
                if (self.chance(1, 3)) continue;
                const name = self.pick(&plain_aliases);
                plain.appendAssumeCapacity(name);
                try self.alias(name);
            }
        }
        try self.out.print(" FROM \"{s}\"", .{self.table.name});
        if (!std.mem.eql(u8, self.table_name, self.table.name)) try self.alias(self.table_name);

        self.aliases = plain.items;
        if (self.chance(1, 2)) {
            try self.out.writeAll(" WHERE ");
            try self.expression(2, constants);
        }
        if (is_grouped) {
            try self.out.writeAll(" GROUP BY ");
            try self.term(count, constants);
            if (self.chance(1, 2)) {
                try self.out.writeAll(" HAVING ");
                for (aggregate_aliases, has_aggregate_alias) |name, is_there| if (is_there) {
                    try self.quoted(name);
                    try self.out.writeAll(" > 0 AND ");
                };
                try self.expression(1, constants);
            }
        }
        if (self.chance(2, 3)) {
            try self.out.writeAll(" ORDER BY ");
            for (0..self.random.intRangeAtMost(usize, 1, 2)) |i| {
                if (i > 0) try self.out.writeAll(", ");
                try self.term(count, constants);
                try self.out.writeAll(self.pick(&.{ "", " DESC", " NULLS LAST", " COLLATE nocase", " COLLATE binary DESC" }));
            }
        }
        if (self.chance(1, 5)) try self.out.writeAll(" LIMIT 2");
    }

    fn term(self: *Generator, count: usize, constants: []const []const u8) !void {
        switch (self.random.uintLessThan(u8, 5)) {
            0 => try self.out.print("{d}", .{self.random.intRangeAtMost(usize, 1, count)}),
            1 => try self.expression(1, constants),
            2 => if (self.chance(1, 4)) try self.out.writeAll(self.pick(&.{ "0", "-1", "- -1", "+1", "99", "1.0", "0x1", "3000000000" })) else try self.column(),
            else => try self.column(),
        }
    }

    fn expression(self: *Generator, depth: usize, constants: []const []const u8) Io.Writer.Error!void {
        if (depth == 0) return if (self.chance(3, 4)) self.column() else self.out.writeAll(self.pick(constants));
        switch (self.random.uintLessThan(u8, 8)) {
            0 => {
                try self.out.writeAll(self.pick(&.{ "abs(", "typeof(", "-(", "NOT (", "(" }));
                try self.expression(depth - 1, constants);
                try self.out.writeAll(")");
            },
            1 => {
                try self.out.writeAll("CASE ");
                try self.expression(depth - 1, constants);
                try self.out.writeAll(" WHEN 1 THEN ");
                try self.expression(depth - 1, constants);
                try self.out.writeAll(" ELSE 3 END");
            },
            2 => {
                try self.out.writeAll("(");
                try self.expression(depth - 1, constants);
                try self.out.writeAll(") IN (1, ");
                try self.expression(depth - 1, constants);
                try self.out.writeAll(")");
            },
            else => {
                try self.out.writeAll("(");
                try self.expression(depth - 1, constants);
                try self.out.print(") {s} (", .{self.pick(&operators)});
                try self.expression(depth - 1, constants);
                try self.out.writeAll(")");
            },
        }
    }

    /// A name that is used as a value. A few of them do not exist.
    fn column(self: *Generator) !void {
        if (self.aliases.len > 0 and self.chance(1, 3)) return self.quoted(self.pick(self.aliases));
        if (self.chance(1, 60)) return self.quoted("nope");
        if (self.chance(1, 4)) {
            if (self.chance(1, 3)) try self.out.writeAll("Main.");
            try self.quoted(self.table_name);
            try self.out.writeAll(".");
        }
        const columns = self.table.columns;
        const is_rowid = std.mem.find(u8, self.table.options, "WITHOUT") == null and self.chance(1, 5);
        try self.quoted(if (is_rowid) self.pick(&.{ "rowid", "oid", "_rowid_" }) else columns[self.random.uintLessThan(usize, columns.len)][0]);
    }

    fn alias(self: *Generator, text: []const u8) !void {
        try self.out.writeAll(" AS ");
        try self.quoted(text);
    }

    /// Writes a name with any quotes and any case.
    fn quoted(self: *Generator, text: []const u8) !void {
        const style = self.random.uintAtMost(usize, quotes.len);
        // A `'` would make it text, and nothing says what sqlite3 does with an unknown name in `"`.
        const is_quoted = !canBeBare(text) or (style < 3 and !std.mem.eql(u8, text, "nope"));
        const quote = if (is_quoted) quotes[style % 3] else .{ "", "" };
        try self.out.writeAll(quote[0]);
        for (text) |byte| try self.out.writeByte(if (self.random.boolean()) std.ascii.toUpper(byte) else std.ascii.toLower(byte));
        try self.out.writeAll(quote[1]);
    }

    fn chance(self: *Generator, numerator: u8, denominator: u8) bool {
        return self.random.uintLessThan(u8, denominator) < numerator;
    }

    fn pick(self: *Generator, from: []const []const u8) []const u8 {
        return from[self.random.uintLessThan(usize, from.len)];
    }
};

test "resolve: random statements have the same rows after their names are resolved" {
    try forEach(struct {
        fn run(_: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            const per_seed = 200;
            var seen: Seen = .{};
            for (0..seeds.count) |seed| {
                errdefer std.debug.print("seed: {d}\n", .{seed});
                var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                var prng: std.Random.DefaultPrng = .init(seed);
                const random = prng.random();
                const sources = try arena.alloc([]const u8, per_seed);
                for (sources) |*source| {
                    var out: Io.Writer.Allocating = .init(arena);
                    const table = &tables[random.uintLessThan(usize, tables.len)];
                    var generator: Generator = .{
                        .out = &out.writer,
                        .random = random,
                        .table = table,
                        .table_name = if (random.boolean()) table.name else "other name",
                    };
                    // Older versions replace other parts with a number before they look up names.
                    try generator.statement(!is_old);
                    source.* = out.written();
                }
                try compare(arena, space, sqlite3, sources, &seen);
            }
            errdefer std.debug.print("{any}\n", .{seen});
            // The comparison means little if few of them have an answer.
            try testing.expect(seen.answered > per_seed * seeds.count / 2);
            try testing.expect(seen.refused > per_seed * seeds.count / 20);
        }
    }.run);
}
