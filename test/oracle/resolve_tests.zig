//! Tests that compare what `azito.resolve` finds for the names in a statement with what the real sqlite3 does.
//!
//! sqlite3 cannot be asked what a name stands for. Instead, every table has a copy with the same rows, whose columns are
//! called `c0`, `c1`, and so on. sqlite3 answers the source on the table, and the statement that azito resolved on the copy.
//! No name that a source uses exists there, so a name that azito takes for something else gives other rows. Of several tables, the
//! copies are called `t0`, `t1`, and so on.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;
const azito = @import("azito");
const oracle = @import("sqlite3.zig");
const query_tests = @import("query_tests.zig");
const seeds = @import("seeds.zig");
const statements = @import("statements.zig");
const Workspace = @import("workspace.zig").Workspace;
const Entry = azito.schema.Entry;
const Query = azito.resolve.Query;
const resolve = azito.resolve;
const sql_select = azito.sql_select;
const sql_token = azito.sql_token;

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

/// These are for joins. Some of their columns have the same name.
const joined_tables = [_]Table{
    .{ .name = "a", .columns = &.{ .{ "id", "INTEGER PRIMARY KEY" }, .{ "k", "" }, .{ "x", "TEXT COLLATE NOCASE" } }, .rows = "(1, 1, 'P'), (2, 2, 'q'), (3, NULL, 'r')" },
    .{ .name = "b", .columns = &.{ .{ "id", "INTEGER PRIMARY KEY" }, .{ "k", "INT" }, .{ "y", "TEXT" } }, .rows = "(1, 1, 'p'), (2, 1, 'pp'), (3, 3, 'Q'), (4, NULL, 'n')" },
    // Here, `id` is an ordinary column.
    .{ .name = "c", .columns = &.{ .{ "k", "INT" }, .{ "z", "INT" }, .{ "id", "INT" } }, .rows = "(1, 7, 4), (3, 8, 1), (5, 9, 2), (2, 6, NULL)" },
    .{ .name = "w", .columns = &.{ .{ "k", "INTEGER PRIMARY KEY" }, .{ "v", "INT" } }, .options = " WITHOUT ROWID", .rows = "(1, 5), (3, 1), (6, 2)" },
    // This hides one name of the rowid.
    .{ .name = "o", .columns = &.{ .{ "oid", "INT" }, .{ "z", "INT" } }, .rows = "(12, 7), (13, 3)" },
};

fn writeTables(arena: Allocator, tables_to_write: []const Table, list: *std.ArrayList(statements.Statement), entries: *std.ArrayList(Entry)) !void {
    for (tables_to_write, 0..) |*table, number| {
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

/// Writes the statement for the copies of its tables.
fn writeQuery(arena: Allocator, out: *Io.Writer, query: *const Query, entries: []const Entry) !void {
    if (query.tables.len < 2) return writeClauses(out, query, entries);
    var text: Io.Writer.Allocating = .init(arena);
    try writeClauses(&text.writer, query, entries);
    // The names of the first table have nothing before them.
    var tokens: sql_token.Tokenizer = .{ .source = text.written() };
    var end: usize = 0;
    var follows_dot = false;
    while (try tokens.next()) |token| {
        try out.writeAll(tokens.source[end..token.start]);
        const word = tokens.source[token.start..token.end];
        const is_column = word[0] == 'c' and word.len > 1 and std.mem.findNone(u8, word[1..], "0123456789") == null;
        if (token.tag == .word and !follows_dot and (is_column or std.mem.eql(u8, word, "rowid"))) try out.writeAll("t0.");
        try out.writeAll(word);
        follows_dot = token.tag == .dot;
        end = token.end;
    }
}

fn writeClauses(out: *Io.Writer, query: *const Query, entries: []const Entry) !void {
    try out.writeAll(if (query.is_distinct) "SELECT DISTINCT " else "SELECT ");
    for (query.columns, 0..) |*column, i| try out.print("{s}{f}", .{ if (i == 0) "" else ", ", &column.expression });
    for (query.tables, 0..) |*table, t| {
        const number = for (entries, 0..) |*entry, i| {
            if (entry == table.entry) break i;
        } else return error.UnknownEntry;
        try out.writeAll(if (t == 0) " FROM" else switch (table.join) {
            .inner => " JOIN",
            .cross => " CROSS JOIN",
            .left => " LEFT JOIN",
            .right => " RIGHT JOIN",
            .full => " FULL JOIN",
        });
        try out.print(" copy{d}", .{number});
        if (query.tables.len > 1) try out.print(" AS t{d}", .{t});
        switch (table.condition) {
            .none => {},
            .on => |conditions| for (conditions, 0..) |condition, i| try out.print("{s}{f}", .{ if (i == 0) " ON " else " AND ", condition }),
            .equal => |pairs| for (pairs, 0..) |pair, i| try out.print("{s}{f} = {f}", .{ if (i == 0) " ON " else " AND ", pair.left, pair.right }),
        }
    }
    if (query.where) |*where| try out.print(" WHERE {f}", .{where});
    for (query.moved, 0..) |condition, i| try out.print("{s}{f}", .{ if (i == 0 and query.where == null) " WHERE " else " AND ", condition });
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
    /// Both refused it, but it has two mistakes, and each named another one.
    refused_for_another: usize = 0,
    /// Nothing has a name in double quotes, so what sqlite3 does depends on how it was built.
    excluded: usize = 0,
};

/// Compares every one of `sources`, which use `tables`.
fn compare(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, sources: []const []const u8, seen: *Seen) !void {
    return compareWith(&tables, .same, arena, space, sqlite3, sources, seen);
}

/// Compares every one of `sources`, which use `joined_tables`. sqlite3 can read the tables of a join in any order.
fn compareJoins(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, sources: []const []const u8, seen: *Seen) !void {
    return compareWith(&joined_tables, .any, arena, space, sqlite3, sources, seen);
}

fn compareWith(used_tables: []const Table, order: query_tests.Order, arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, sources: []const []const u8, seen: *Seen) !void {
    var log: Io.Writer.Allocating = .init(arena);
    errdefer std.debug.print("{s}", .{log.written()});
    var list: std.ArrayList(statements.Statement) = .empty;
    var entries: std.ArrayList(Entry) = .empty;
    try writeTables(arena, used_tables, &list, &entries);
    const setup_len = list.items.len;

    const Outcome = union(enum) { written: []const u8, refused: resolve.Error };
    const outcomes = try arena.alloc(Outcome, sources.len);
    for (sources, outcomes, 0..) |source, *outcome, i| {
        errdefer std.debug.print("source: {s}\n", .{source});
        var reader: sql_select.Reader = .init(arena, source);
        const select = (try reader.next()).?;
        if (resolve.resolve(arena, &select, entries.items)) |query| {
            var out: Io.Writer.Allocating = .init(arena);
            try writeQuery(arena, &out.writer, &query, entries.items);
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
                switch (order) {
                    .same => try testing.expectEqualDeep(answer.rows, answer_to_written.rows),
                    .any => try testing.expectEqualDeep(try query_tests.sorted(arena, answer.rows), try query_tests.sorted(arena, answer_to_written.rows)),
                }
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
                if (hasReason(message, err)) {
                    seen.refused += 1;
                } else {
                    try testing.expect(try hasBothMistakes(arena, space, sqlite3, list.items[0..setup_len], entries.items, source, err, message, &log.writer));
                    seen.refused_for_another += 1;
                }
            },
        }
    }
}

/// Whether two terms of the `ORDER BY` have the two mistakes: the one that azito named with `err`, and the one that sqlite3 named with `message`.
/// sqlite3 looks up the names in all terms before it checks the numbers of columns, so which one it names first is not compared.
///
/// This looks at the statement with each of the terms alone. `setup` creates the tables of `entries`.
fn hasBothMistakes(
    arena: Allocator,
    space: Workspace,
    sqlite3: oracle.Sqlite3,
    setup: []const statements.Statement,
    entries: []const Entry,
    source: []const u8,
    err: resolve.Error,
    message: []const u8,
    log: *Io.Writer,
) !bool {
    var reader: sql_select.Reader = .init(arena, source);
    const select = (try reader.next()).?;
    var list: std.ArrayList(statements.Statement) = .empty;
    try list.appendSlice(arena, setup);
    const found = try arena.alloc(?resolve.Error, select.order_by.len);
    for (select.order_by, found, 0..) |term, *mistake, i| {
        var alone = select;
        alone.order_by = &.{term};
        mistake.* = if (resolve.resolve(arena, &alone, entries)) |_| null else |other| switch (other) {
            error.OutOfMemory => return other,
            else => other,
        };
        try list.append(arena, .{ .sql = try std.fmt.allocPrint(arena, "CREATE TEMP TABLE alone{d} AS {f}", .{ i, &alone }), .columns = 0 });
    }
    const answers = try statements.run(arena, space, sqlite3, ":memory:", list.items, log);
    var has_ours = false;
    var has_theirs = false;
    for (found, answers[setup.len..]) |mistake, answer| {
        const ours = mistake orelse continue;
        // Both have to name the same mistake in the term.
        if (!hasReason(answer.refusal orelse continue, ours)) continue;
        if (ours == err) has_ours = true else if (hasReason(message, ours)) has_theirs = true;
    }
    return has_ours and has_theirs;
}

/// Whether `message` is something that sqlite3 can say where azito gives `err`.
fn hasReason(message: []const u8, err: resolve.Error) bool {
    for (reasonsOf(err)) |reason| if (std.mem.find(u8, message, reason) != null) return true;
    return false;
}

/// What sqlite3 can say where azito gives `err`.
fn reasonsOf(err: resolve.Error) []const []const u8 {
    return switch (err) {
        error.UnknownTable => &.{"no such table: "},
        error.MissingTable => &.{"no tables specified"},
        error.UnknownIndex => &.{"no such index: "},
        error.UnknownColumn => &.{"no such column: "},
        error.AmbiguousColumn => &.{ "ambiguous column name: ", "ambiguous reference to " },
        error.UnknownJoinColumn => &.{"cannot join using column "},
        error.TableNotJoinedYet => &.{"ON clause references tables to its right"},
        error.TooManyTables => &.{ "at most 64 tables in a join", "too many FROM clause terms, max: 200" },
        error.MisusedAlias => &.{ "misuse of aliased aggregate ", "misuse of aggregate: ", "aggregate functions are not allowed in the GROUP BY clause" },
        error.MisusedAggregate => &.{ "misuse of aggregate function ", "aggregate functions are not allowed in the GROUP BY clause" },
        error.MisusedHaving => &.{"HAVING clause on a non-aggregate query"},
        error.OutOfRange => &.{ " ORDER BY term out of range - should be between 1 and ", " GROUP BY term out of range - should be between 1 and " },
        error.ColumnCountMismatch => &.{" do not have the same number of result columns"},
        error.UnmatchedOrderTerm => &.{" ORDER BY term does not match any column in the result set"},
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

test "resolve: another reason is accepted only if two terms of the ORDER BY have mistakes" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            const two_mistakes = [_][]const u8{
                "SELECT i FROM t ORDER BY 99 COLLATE nocase, nope",
                "SELECT i FROM t ORDER BY 99 DESC, (nope) AND true",
                "SELECT i FROM t ORDER BY i, 99, a, nope LIMIT 2",
            };
            var seen: Seen = .{};
            try compare(arena, space, sqlite3, &two_mistakes, &seen);
            // Which one sqlite3 names first does not matter.
            try testing.expectEqual(two_mistakes.len, seen.refused + seen.refused_for_another);

            var setup: std.ArrayList(statements.Statement) = .empty;
            var entries: std.ArrayList(Entry) = .empty;
            try writeTables(arena, &tables, &setup, &entries);
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}", .{log.written()});
            const unknown = "no such column: nope";
            for ([_]struct { []const u8, resolve.Error, []const u8, bool }{
                .{ "SELECT i FROM t ORDER BY 99, nope", error.OutOfRange, unknown, true },
                .{ "SELECT i FROM t ORDER BY nope, 99", error.UnknownColumn, "1st ORDER BY term out of range - should be between 1 and 1", true },
                // One of the two mistakes is not there.
                .{ "SELECT i FROM t ORDER BY 1, nope", error.OutOfRange, unknown, false },
                .{ "SELECT i FROM t ORDER BY 99, i", error.OutOfRange, unknown, false },
                .{ "SELECT i FROM t ORDER BY 99, nope", error.AmbiguousColumn, unknown, false },
                .{ "SELECT i FROM t ORDER BY 99, nope", error.OutOfRange, "no such table: t", false },
                // Nothing tells them apart.
                .{ "SELECT i FROM t ORDER BY 99", error.OutOfRange, unknown, false },
                .{ "SELECT nope FROM t", error.OutOfRange, unknown, false },
            }) |case| {
                const source, const err, const message, const expected = case;
                errdefer std.debug.print("source: {s}\nazito: {t}\nsqlite3: {s}\n", .{ source, err, message });
                try testing.expectEqual(expected, try hasBothMistakes(arena, space, sqlite3, setup.items, entries.items, source, err, message, &log.writer));
            }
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

test "resolve: well-known joins have the answers of sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            const answered = [_][]const u8{
                "SELECT * FROM a, b",
                "SELECT * FROM a p, a q",
                "SELECT p.id, q.id, p.x, main.Q.x FROM a p, a q",
                "SELECT x, y, a.id, B.k FROM a, b",
                "SELECT b.*, 1, a.* FROM a JOIN b ON a.k = b.k",
                "SELECT x, z FROM a CROSS JOIN c WHERE a.k = c.k ORDER BY z",
                "SELECT k FROM a JOIN b USING (k)",
                "SELECT k, a.k, b.k, * FROM a LEFT JOIN b USING (K)",
                "SELECT k, id, * FROM a NATURAL JOIN b",
                "SELECT k, * FROM a NATURAL LEFT JOIN b NATURAL LEFT JOIN w",
                "SELECT a.*, b.* FROM a JOIN b USING (id, k)",
                "SELECT * FROM a JOIN a USING (id, k, x)",
                "SELECT a.* FROM a JOIN a USING (id, k, x)",
                // The first of the two is compared.
                "SELECT count(*) FROM a, c JOIN b USING (k)",
                "SELECT count(*) FROM c, a JOIN b USING (k)",
                "SELECT count(*) FROM a JOIN b ON b.id = c.id JOIN c",
                "SELECT x, z FROM a JOIN b ON y = 'p' AND b.k = c.k JOIN c",
                "SELECT x, y FROM a LEFT JOIN b ON 0 AND c.id JOIN c",
                "SELECT a.id + 1 AS n, y FROM a LEFT JOIN b ON n = b.id",
                "SELECT 0 AS n, x FROM a LEFT JOIN b ON n",
                "SELECT a.k = b.k AS n, x, y FROM a LEFT JOIN b ON n COLLATE nocase AND a.id = 1",
                "SELECT a.k = b.k AS n, x, y FROM a LEFT JOIN b ON n IS 1 AND +n",
                "SELECT x, count(*) AS n FROM a, b GROUP BY x HAVING n > 1 ORDER BY n",
                "SELECT 7 AS id FROM a, b ORDER BY id",
                "SELECT * FROM a, b ORDER BY id, y",
                "SELECT w.k, w.v, z FROM w JOIN c ON v = z OR w.k = c.k",
            };
            // Older versions have no `RIGHT` and `FULL JOIN`, or choose another table for the rowid.
            const only_new = [_][]const u8{
                "SELECT count(*) FROM a JOIN b ON b.id = c.id JOIN c LEFT JOIN w",
                "SELECT count(*) FROM a LEFT JOIN w ON 1 JOIN b ON b.id = c.id JOIN c",
                "SELECT c.id AS n FROM a LEFT JOIN b ON n JOIN c",
                "SELECT rowid, oid FROM a, w",
                "SELECT oid, o.rowid, a._rowid_ FROM a, o",
                "SELECT k, a.k, b.k FROM a RIGHT JOIN b USING (k)",
                "SELECT * FROM a RIGHT JOIN b USING (k)",
                "SELECT a.* FROM a RIGHT JOIN b USING (k)",
                "SELECT k, a.k, b.k FROM a FULL JOIN b USING (k)",
                "SELECT * FROM a FULL JOIN b USING (k)",
                "SELECT a.*, b.* FROM a FULL JOIN b USING (k)",
                "SELECT k, * FROM a FULL JOIN b USING (k) FULL JOIN c USING (k)",
                "SELECT k, * FROM a FULL JOIN b USING (k) JOIN c USING (k)",
                "SELECT k, * FROM a FULL JOIN b USING (k) RIGHT JOIN c USING (k)",
                "SELECT k, * FROM a RIGHT JOIN b USING (k) JOIN c USING (k)",
                "SELECT k, * FROM a RIGHT JOIN b USING (k) FULL JOIN c USING (k)",
                "SELECT k, * FROM a LEFT JOIN b USING (k) RIGHT JOIN c USING (k)",
                "SELECT k, * FROM a FULL JOIN b USING (k) JOIN c USING (k) RIGHT JOIN w USING (k)",
                "SELECT k, count(*) FROM a FULL JOIN b USING (k) GROUP BY k HAVING k > 1",
                "SELECT id, a.id FROM a FULL JOIN a USING (id)",
                "SELECT * FROM a NATURAL FULL JOIN a",
                "SELECT * FROM a RIGHT JOIN b ON a.k = b.k JOIN c ON a.k = c.k",
            };
            const refused = [_][]const u8{
                "SELECT id FROM a, b",                  "SELECT * FROM a, a",                                       "SELECT a.id FROM a, a",                                                 "SELECT a.* FROM a, a",
                "SELECT z.id FROM a, b",                "SELECT z.* FROM a, b",                                     "SELECT a.y FROM a, b",                                                  "SELECT a.id FROM a p, b",
                "SELECT x.* FROM a x, b x",             "SELECT 1 FROM a, nope",                                    "SELECT 1 FROM a, b INDEXED BY nope",                                    "SELECT 1 FROM a, b LIMIT id",
                "SELECT 1 AS k FROM a, b WHERE k",      "SELECT 1 AS k FROM a, b ORDER BY k + 1",                   "SELECT 1 FROM a, b GROUP BY id",                                        "SELECT count(*) FROM a, b GROUP BY x HAVING id",
                "SELECT count(id) FROM a, b",           "SELECT \"id\" FROM a, b",                                  "SELECT 1 FROM a JOIN b ON id",                                          "SELECT k FROM a JOIN b USING (k), c",
                "SELECT k FROM a, c JOIN b USING (k)",  "SELECT 1 FROM a JOIN b USING (x)",                         "SELECT 1 FROM a JOIN b USING (y)",                                      "SELECT 1 FROM a JOIN b USING (id, nope)",
                "SELECT 1 FROM a JOIN b USING (rowid)", "SELECT nope FROM a JOIN b USING (nope)",                   "SELECT 1 FROM a JOIN b ON count(*)",                                    "SELECT count(*) AS n FROM a JOIN b ON n",
                "SELECT 1 FROM a JOIN b ON nope",       "SELECT count(*) FROM a LEFT JOIN b ON b.id = c.id JOIN c", "SELECT c.id AS n FROM a JOIN b LEFT JOIN w ON w.k + (z IN (1)) JOIN c",
            };
            const only_new_refused = [_][]const u8{
                "SELECT rowid FROM a, b",                                   "SELECT a.rowid FROM a, a",
                "SELECT 5 AS rowid FROM a, b WHERE rowid",                  "SELECT _rowid_ FROM a, o",
                "SELECT 1 FROM a, c RIGHT JOIN b USING (k)",                "SELECT 1 FROM a, c JOIN b USING (k) RIGHT JOIN w ON 1",
                "SELECT k FROM a FULL JOIN b USING (k) JOIN c ON 1",        "SELECT * FROM a FULL JOIN a USING (id)",
                "SELECT 1 FROM a RIGHT JOIN b ON b.id = c.id JOIN c",       "SELECT 1 FROM a FULL JOIN b ON b.id = c.id JOIN c",
                "SELECT 1 FROM a JOIN b ON b.id = c.id FULL JOIN c",        "SELECT 1 FROM a RIGHT JOIN w JOIN b ON b.id = c.id JOIN c",
                "SELECT z AS n FROM a LEFT JOIN b ON 1 AND n JOIN c",       "SELECT z AS n FROM a LEFT JOIN b ON 1 OR n JOIN c",
                "SELECT 1 FROM a LEFT JOIN b ON c.id JOIN c ORDER BY nope",
            };
            var seen: Seen = .{};
            try compareJoins(arena, space, sqlite3, &answered, &seen);
            try testing.expectEqualDeep(Seen{ .answered = answered.len }, seen);
            try compareJoins(arena, space, sqlite3, &refused, &seen);
            try testing.expectEqualDeep(Seen{ .answered = answered.len, .refused = refused.len }, seen);
            if (is_old) return;
            try compareJoins(arena, space, sqlite3, &only_new, &seen);
            try compareJoins(arena, space, sqlite3, &only_new_refused, &seen);
            try testing.expectEqualDeep(Seen{ .answered = answered.len + only_new.len, .refused = refused.len + only_new_refused.len }, seen);
        }
    }.run);
}

test "resolve: as many tables can be joined as in sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            const joins: [resolve.max_tables][]const u8 = @splat(" NATURAL JOIN a");
            const most = try std.mem.concat(arena, u8, joins[1..]);
            const too_many = try std.mem.concat(arena, u8, &joins);
            var seen: Seen = .{};
            try compareJoins(arena, space, sqlite3, &.{
                try std.fmt.allocPrint(arena, "SELECT * FROM a{s}", .{most}),
                try std.fmt.allocPrint(arena, "SELECT * FROM a{s}", .{too_many}),
                try std.fmt.allocPrint(arena, "SELECT nope FROM a{s}", .{too_many}),
                try std.fmt.allocPrint(arena, "SELECT nope FROM a{0s}{0s}{0s}{0s}", .{too_many}),
            }, &seen);
            try testing.expectEqualDeep(Seen{ .answered = 1, .refused = 3 }, seen);
        }
    }.run);
}

/// Makes joins whose names are mostly in one or more of the tables.
const JoinGenerator = struct {
    out: *Io.Writer,
    random: std.Random,
    /// The tables of the statement, and what each of them is called.
    chosen: std.ArrayList(struct { table: *const Table, name: []const u8 }),
    /// The alias of the first column of the result, if its name can be used.
    alias: ?[]const u8 = null,

    const aliases = [_][]const u8{ "n", "k", "id", "rowid", "z" };

    fn statement(self: *JoinGenerator) !void {
        const count = self.random.intRangeAtMost(usize, 2, 4);
        var from_buffer: [1024]u8 = undefined;
        var from: Io.Writer = .fixed(&from_buffer);
        const out = self.out;
        // The names of the tables have to be known first.
        for (0..count) |i| {
            const table = &joined_tables[self.random.uintLessThan(usize, joined_tables.len)];
            // Two tables can get the same name.
            const name = if (self.chance(1, 3)) table.name else if (self.chance(1, 8)) "p" else ([_][]const u8{ "p", "q", "r", "s" })[i];
            self.chosen.appendAssumeCapacity(.{ .table = table, .name = name });
        }

        try out.writeAll("SELECT ");
        const alias = if (self.chance(1, 2)) self.pick(&aliases) else null;
        try self.expression(1);
        if (alias) |name| try out.print(" AS {s}", .{name});
        for (0..self.random.uintAtMost(usize, 2)) |_| {
            try out.writeAll(", ");
            switch (self.random.uintLessThan(u8, 4)) {
                0 => try out.writeAll("*"),
                1 => try out.print("{s}.*", .{self.chosen.items[self.random.uintLessThan(usize, count)].name}),
                2 => try self.column(true),
                else => try self.column(false),
            }
        }

        self.alias = alias;
        self.out = &from;
        for (0..count) |i| try self.source(i);
        self.out = out;
        try out.print(" FROM {s}", .{from.buffered()});
        if (self.chance(1, 3)) {
            try out.writeAll(" WHERE ");
            try self.expression(1);
        }
        if (self.chance(1, 4)) {
            try out.writeAll(" ORDER BY ");
            try self.expression(self.random.uintAtMost(usize, 1));
        }
    }

    fn source(self: *JoinGenerator, index: usize) !void {
        const is_natural = index > 0 and self.chance(1, 5);
        if (index > 0) {
            if (is_natural) try self.out.writeAll(" NATURAL");
            const joins = [_][]const u8{ " JOIN ", " LEFT JOIN ", " RIGHT JOIN ", " FULL JOIN ", " CROSS JOIN ", " JOIN " };
            try self.out.writeAll(self.pick(&joins));
        }
        const item = &self.chosen.items[index];
        try self.out.writeAll(item.table.name);
        if (item.name.ptr != item.table.name.ptr) try self.out.print(" AS {s}", .{item.name});
        if (index == 0 or is_natural) return;
        switch (self.random.uintLessThan(u8, 8)) {
            0 => {},
            1, 2 => {
                try self.out.writeAll(" ON ");
                try self.expression(1);
            },
            3 => try self.out.print(" USING ({s})", .{self.pick(&.{ "id", "z", "k, id", "oid", "nope" })}),
            else => try self.out.writeAll(" USING (k)"),
        }
    }

    /// There is no `IS` and no function, because around these, sqlite3 can name another one of two mistakes.
    fn expression(self: *JoinGenerator, depth: usize) !void {
        if (depth == 0) return if (self.chance(5, 6)) self.column(false) else self.out.writeAll(self.pick(&.{ "0", "1", "3" }));
        try self.out.writeAll(self.pick(&.{ "(", "(", "(NOT ", "(-" }));
        try self.expression(depth - 1);
        try self.out.print(" {s} ", .{self.pick(&.{ "=", "=", "<", "+", "AND", "OR" })});
        try self.expression(depth - 1);
        try self.out.writeAll(")");
    }

    /// Writes a name that is mostly there. A column with text comes only if `is_alone`, because in an expression, `coalesce` does not
    /// have the affinity and the collation of its first column, unlike the columns that sqlite3 makes one of.
    fn column(self: *JoinGenerator, is_alone: bool) !void {
        if (self.alias) |name| if (self.chance(1, 6)) return self.out.writeAll(name);
        if (self.chance(1, 40)) return self.out.writeAll(self.pick(&.{ "nope", "z.id", "a.y" }));
        const item = &self.chosen.items[self.random.uintLessThan(usize, self.chosen.items.len)];
        const columns = item.table.columns;
        const chosen_column = columns[self.random.uintLessThan(usize, columns.len)];
        const is_text = std.mem.startsWith(u8, chosen_column[1], "TEXT");
        const name = if (self.chance(1, 8)) self.pick(&.{ "rowid", "oid", "_rowid_" }) else if (is_text and !is_alone) "k" else chosen_column[0];
        if (self.chance(3, 4)) try self.out.print("{s}.", .{item.name});
        try self.out.writeAll(name);
    }

    fn chance(self: *JoinGenerator, numerator: u8, denominator: u8) bool {
        return self.random.uintLessThan(u8, denominator) < numerator;
    }

    fn pick(self: *JoinGenerator, from: []const []const u8) []const u8 {
        return from[self.random.uintLessThan(usize, from.len)];
    }
};

test "resolve: random joins have the same rows after their names are resolved" {
    try forEach(struct {
        fn run(_: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions have no `RIGHT` and `FULL JOIN`, or other rules for them.
            if (is_old) return;
            const per_seed = 400;
            var seen: Seen = .{};
            for (0..seeds.count) |seed| {
                errdefer std.debug.print("seed: {d}\n", .{seed});
                var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                var prng: std.Random.DefaultPrng = .init(seed);
                const sources = try arena.alloc([]const u8, per_seed);
                for (sources) |*source| {
                    var out: Io.Writer.Allocating = .init(arena);
                    var generator: JoinGenerator = .{ .out = &out.writer, .random = prng.random(), .chosen = try .initCapacity(arena, 4) };
                    try generator.statement();
                    source.* = out.written();
                }
                try compareJoins(arena, space, sqlite3, sources, &seen);
            }
            errdefer std.debug.print("{any}\n", .{seen});
            // The comparison means little if few of them have an answer.
            try testing.expect(seen.answered > per_seed * seeds.count / 5);
            try testing.expect(seen.refused > per_seed * seeds.count / 5);
        }
    }.run);
}
