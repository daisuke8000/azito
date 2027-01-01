//! Tests that compare the rows of `azito.Database.prepare` with those of the real sqlite3.
//!
//! Each statement is compared with two others: with the one that has the values written in the places of the variables, and with the same one
//! in sqlite3, which gets the same values for its variables. The second one also tells whether azito refuses the same.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;
const azito = @import("azito");
const create = query_tests.create;
const forEach = @import("evaluate_tests.zig").forEach;
const Opened = @import("database_tests.zig").Opened;
const oracle = @import("sqlite3.zig");
const Outcome = query_tests.Outcome;
const query_gen = @import("query_gen.zig");
const query_tests = @import("query_tests.zig");
const seeds = @import("seeds.zig");
const statements = @import("statements.zig");
const Value = azito.record.Value;
const Workspace = @import("workspace.zig").Workspace;

/// One value for a variable, which is chosen by its number or its name.
const Binding = struct { union(enum) { number: usize, name: []const u8 }, Value };

/// One run of a statement.
const Run = struct {
    bindings: []const Binding,
    /// The statement with the values in the places of the variables. null if there is nothing to compare with.
    literal: ?[]const u8,
};

const Case = struct {
    sql: []const u8,
    /// These follow each other, so a value that is not set again stays.
    runs: []const Run,
    /// Whether the rows have to come in the same order.
    is_ordered: bool = true,
};

/// How many runs had each kind of answer.
const Seen = struct {
    with_rows: usize = 0,
    without_rows: usize = 0,
    refused: usize = 0,
    /// Runs that gave the rows of the statement with the values written in it.
    same_as_literal: usize = 0,
    /// Runs where only one of these two was refused. sqlite3 can leave out more of a statement if it knows the values when it reads it.
    refused_once: usize = 0,
    /// Comparisons without what depends on a row that sqlite3 leaves open, because the rest of the answers differed.
    with_open_row: usize = 0,
};

/// Sets the values and runs the statement. Adds what sqlite3 needs to set the same values to `parameters`.
fn answer(arena: Allocator, statement: *azito.database.Statement, bindings: []const Binding, parameters: *std.StringArrayHashMapUnmanaged(Value)) !Outcome {
    for (bindings) |binding| {
        const variable, const value = binding;
        const given: azito.database.Value = .fromRecord(value, .utf8);
        const name = switch (variable) {
            .number => |number| number: {
                try statement.bind(number, given);
                // sqlite3 looks for the value by the name, if the variable has one.
                for (statement.select.variables.named) |named| if (named.number == number) break :number try arena.dupe(u8, named.name);
                break :number try std.fmt.allocPrint(arena, "?{d}", .{number});
            },
            .name => |name| name: {
                try statement.bindName(name, given);
                break :name name;
            },
        };
        try parameters.put(arena, name, value);
    }
    return query_tests.collect(arena, if (statement.query()) |rows| rows else |err| switch (err) {
        error.StatementRunning => |e| return e,
        else => |e| e,
    });
}

/// Compares every run of `cases` on `database`, which `db` has open.
fn compare(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, database: []const u8, db: *azito.Database, cases: []const Case, seen: *Seen) !void {
    var log: Io.Writer.Allocating = .init(arena);
    errdefer std.debug.print("{s}", .{log.written()});
    var list: std.ArrayList(statements.Statement) = .empty;
    var outcomes: std.ArrayList(Outcome) = .empty;
    var parameters_of_runs: std.ArrayList([]const statements.Parameter) = .empty;
    for (cases) |case| {
        errdefer std.debug.print("sql: {s}\n", .{case.sql});
        const prepared: query_tests.Error!*azito.database.Statement = db.prepare(case.sql);
        defer if (prepared) |statement| statement.deinit() else |_| {};
        var parameters: std.StringArrayHashMapUnmanaged(Value) = .empty;
        for (case.runs) |run| {
            const outcome: Outcome = if (prepared) |statement| try answer(arena, statement, run.bindings, &parameters) else |err| .{ .refusal = err };
            try outcomes.append(arena, outcome);
            const given = try arena.alloc(statements.Parameter, parameters.count());
            for (given, parameters.keys(), parameters.values()) |*parameter, name, value| parameter.* = .{ .name = name, .value = value };
            try parameters_of_runs.append(arena, given);
            try addQuery(arena, &list, case.sql, given, outcome.column_count);
            if (run.literal) |sql| try addQuery(arena, &list, sql, &.{}, outcome.column_count);
        }
    }
    var answers = try statements.run(arena, space, sqlite3, database, list.items, &log.writer);
    var rest = outcomes.items;
    var rest_of_parameters = parameters_of_runs.items;
    for (cases) |case| for (case.runs, 0..) |run, i| {
        const outcome = rest[0];
        rest = rest[1..];
        const asked: query_tests.Asked = .{ .sql = case.sql, .parameters = rest_of_parameters[0] };
        rest_of_parameters = rest_of_parameters[1..];
        errdefer std.debug.print("sql: {s}\nrun {d}: {any}\nliteral: {?s}\nazito: {any}\n", .{ case.sql, i, run.bindings, run.literal, outcome });
        const bound = takeAnswer(&answers, outcome.column_count);
        errdefer std.debug.print("sqlite3: {any} {?s}\n", .{ bound.rows, bound.refusal });
        const expectSame = if (case.is_ordered) &query_tests.expectSameOrder else &query_tests.expectSameAnswer;
        expectSame(arena, bound.rows, bound.refusal, outcome) catch |difference| {
            try query_tests.compareWithoutOpenRow(arena, space, sqlite3, database, db, asked, asked, case.is_ordered, difference, &log.writer);
            seen.with_open_row += 1;
        };
        const kind = if (outcome.refusal != null) &seen.refused else if (outcome.rows.len > 0) &seen.with_rows else &seen.without_rows;
        kind.* += 1;
        const literal_sql = run.literal orelse continue;
        const literal = takeAnswer(&answers, outcome.column_count);
        errdefer std.debug.print("sqlite3 with the literals: {any} {?s}\n", .{ literal.rows, literal.refusal });
        if (outcome.refusal != null or literal.refusal != null) {
            seen.refused_once += @intFromBool((outcome.refusal == null) != (literal.refusal == null));
            continue;
        }
        expectSame(arena, literal.rows, null, outcome) catch |difference| {
            try query_tests.compareWithoutOpenRow(arena, space, sqlite3, database, db, .{ .sql = literal_sql }, asked, case.is_ordered, difference, &log.writer);
            seen.with_open_row += 1;
        };
        seen.same_as_literal += 1;
    };
}

/// Adds what lets sqlite3 answer `sql`. It puts the rows into a table, because in the SQL that `statements.zig` puts around a `SELECT`, it would
/// compute some constants earlier than in the statement alone. `column_count` is null if azito refused the statement.
fn addQuery(arena: Allocator, list: *std.ArrayList(statements.Statement), sql: []const u8, parameters: []const statements.Parameter, column_count: ?usize) !void {
    const n = list.items.len;
    const count = column_count orelse {
        return list.append(arena, .{ .sql = try std.fmt.allocPrint(arena, "CREATE TEMP TABLE answer{d} AS {s}", .{ n, sql }), .columns = 0, .parameters = parameters });
    };
    var columns: Io.Writer.Allocating = .init(arena);
    // Without a type, a column keeps every value as it is.
    for (0..count) |i| try columns.writer.print("{s}c{d}", .{ if (i == 0) "" else ", ", i });
    try list.append(arena, .{ .sql = try std.fmt.allocPrint(arena, "CREATE TEMP TABLE answer{d}({s})", .{ n, columns.written() }), .columns = 0 });
    try list.append(arena, .{ .sql = try std.fmt.allocPrint(arena, "INSERT INTO answer{d} {s}", .{ n, sql }), .columns = 0, .parameters = parameters });
    try list.append(arena, .{ .sql = try std.fmt.allocPrint(arena, "SELECT * FROM answer{d} ORDER BY rowid", .{n}), .columns = count });
}

/// Takes the answers to what one `addQuery` added.
fn takeAnswer(answers: *[]const statements.Answer, column_count: ?usize) statements.Answer {
    const count: usize = if (column_count == null) 1 else 3;
    defer answers.* = answers.*[count..];
    return if (column_count == null) answers.*[0] else .{ .rows = answers.*[2].rows, .refusal = answers.*[1].refusal };
}

const zero: Value = .{ .integer = 0 };
const one: Value = .{ .integer = 1 };
const two: Value = .{ .integer = 2 };
const nine: Value = .{ .integer = 9 };

test "variables: a statement with values has the answers of sqlite3 to the one with literals" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "known.db", query_tests.known_tables);
            var opened: Opened = undefined;
            try opened.init(space, "known.db");
            defer opened.deinit();
            const all = "SELECT ?1, typeof(?1), ?1 IS NULL, ?1 || 'x', -?1, ?1 = '1', ?1 IN (1, 2, 'one')";
            const cases = [_]Case{
                // Every type of value.
                .{ .sql = all, .runs = &.{
                    .{ .bindings = &.{}, .literal = "SELECT NULL, 'null', 1, NULL, NULL, NULL, NULL" },
                    .{ .bindings = &.{.{ .{ .number = 1 }, one }}, .literal = "SELECT 1, 'integer', 0, '1x', -1, 0, 1" },
                    .{ .bindings = &.{.{ .{ .number = 1 }, .{ .integer = std.math.minInt(i64) } }}, .literal = "SELECT -9223372036854775808, 'integer', 0, '-9223372036854775808x', 9223372036854775808, 0, 0" },
                    .{ .bindings = &.{.{ .{ .number = 1 }, .{ .real = 1 } }}, .literal = "SELECT 1.0, 'real', 0, '1.0x', -1.0, 0, 1" },
                    .{ .bindings = &.{.{ .{ .number = 1 }, .{ .real = -std.math.inf(f64) } }}, .literal = "SELECT -9e999, 'real', 0, -9e999 || 'x', 9e999, 0, 0" },
                    .{ .bindings = &.{.{ .{ .number = 1 }, .{ .text = "one" } }}, .literal = "SELECT 'one', 'text', 0, 'onex', -'one', 0, 1" },
                    .{ .bindings = &.{.{ .{ .number = 1 }, .{ .text = "" } }}, .literal = "SELECT '', 'text', 0, 'x', -'', 0, 0" },
                    .{ .bindings = &.{.{ .{ .number = 1 }, .{ .blob = "1" } }}, .literal = "SELECT x'31', 'blob', 0, '1x', -x'31', 0, 0" },
                    .{ .bindings = &.{.{ .{ .number = 1 }, .null }}, .literal = "SELECT NULL, 'null', 1, NULL, NULL, NULL, NULL" },
                } },
                // The three forms, and how they get their numbers.
                .{ .sql = "SELECT ?, :a, ?1, ?5, ?, :a, :A, ?2", .runs = &.{
                    .{ .bindings = &.{ .{ .{ .number = 1 }, one }, .{ .{ .name = ":a" }, two }, .{ .{ .number = 5 }, .{ .text = "five" } }, .{ .{ .number = 6 }, .{ .text = "six" } }, .{ .{ .name = ":A" }, nine } }, .literal = "SELECT 1, 2, 1, 'five', 'six', 2, 9, 2" },
                    .{ .bindings = &.{ .{ .{ .number = 2 }, .{ .text = "two" } }, .{ .{ .number = 7 }, .null } }, .literal = "SELECT 1, 'two', 1, 'five', 'six', 'two', NULL, 'two'" },
                } },
                // The column decides how a value is converted and compared.
                .{ .sql = "SELECT id FROM t WHERE i = :v OR s = :v OR x = :v", .runs = &.{
                    .{ .bindings = &.{.{ .{ .name = ":v" }, two }}, .literal = "SELECT id FROM t WHERE i = 2 OR s = 2 OR x = 2" },
                    .{ .bindings = &.{.{ .{ .name = ":v" }, .{ .text = "1" } }}, .literal = "SELECT id FROM t WHERE i = '1' OR s = '1' OR x = '1'" },
                    .{ .bindings = &.{.{ .{ .name = ":v" }, .{ .text = "ONE" } }}, .literal = "SELECT id FROM t WHERE i = 'ONE' OR s = 'ONE' OR x = 'ONE'" },
                    .{ .bindings = &.{.{ .{ .name = ":v" }, .{ .blob = "1" } }}, .literal = "SELECT id FROM t WHERE i = x'31' OR s = x'31' OR x = x'31'" },
                    .{ .bindings = &.{.{ .{ .name = ":v" }, .{ .real = 1e300 } }}, .literal = "SELECT id FROM t WHERE i = 1e300 OR s = 1e300 OR x = 1e300" },
                } },
                .{ .sql = "SELECT id, upper(s) FROM t WHERE s LIKE ? ESCAPE ? AND id BETWEEN ? AND ?", .runs = &.{
                    .{ .bindings = &.{ .{ .{ .number = 1 }, .{ .text = "o%" } }, .{ .{ .number = 2 }, .{ .text = "!" } }, .{ .{ .number = 3 }, zero }, .{ .{ .number = 4 }, nine } }, .literal = "SELECT id, upper(s) FROM t WHERE s LIKE 'o%' ESCAPE '!' AND id BETWEEN 0 AND 9" },
                    .{ .bindings = &.{ .{ .{ .number = 1 }, .{ .text = "%!%" } }, .{ .{ .number = 4 }, two } }, .literal = "SELECT id, upper(s) FROM t WHERE s LIKE '%!%' ESCAPE '!' AND id BETWEEN 0 AND 2" },
                    .{ .bindings = &.{.{ .{ .number = 2 }, .{ .text = "ab" } }}, .literal = "SELECT id, upper(s) FROM t WHERE s LIKE '%!%' ESCAPE 'ab' AND id BETWEEN 0 AND 2" },
                } },
                // The rows are looked for by the rowid.
                .{ .sql = "SELECT id, s FROM t WHERE id = ?", .runs = &.{
                    .{ .bindings = &.{.{ .{ .number = 1 }, two }}, .literal = "SELECT id, s FROM t WHERE id = 2" },
                    .{ .bindings = &.{.{ .{ .number = 1 }, .{ .text = " 9.0 " } }}, .literal = "SELECT id, s FROM t WHERE id = ' 9.0 '" },
                    .{ .bindings = &.{.{ .{ .number = 1 }, .{ .real = 1.5 } }}, .literal = "SELECT id, s FROM t WHERE id = 1.5" },
                    .{ .bindings = &.{.{ .{ .number = 1 }, .null }}, .literal = "SELECT id, s FROM t WHERE id = NULL" },
                } },
                .{ .sql = "SELECT id FROM t WHERE (id IN (:a, :b, 5) OR id > :c) ORDER BY id DESC LIMIT :n OFFSET :m", .runs = &.{
                    .{ .bindings = &.{ .{ .{ .name = ":a" }, one }, .{ .{ .name = ":b" }, two }, .{ .{ .name = ":n" }, nine }, .{ .{ .name = ":m" }, zero } }, .literal = "SELECT id FROM t WHERE (id IN (1, 2, 5) OR id > NULL) ORDER BY id DESC LIMIT 9 OFFSET 0" },
                    .{ .bindings = &.{ .{ .{ .name = ":c" }, .{ .integer = 6 } }, .{ .{ .name = ":n" }, .{ .text = "2" } }, .{ .{ .name = ":m" }, one } }, .literal = "SELECT id FROM t WHERE (id IN (1, 2, 5) OR id > 6) ORDER BY id DESC LIMIT '2' OFFSET 1" },
                    .{ .bindings = &.{.{ .{ .name = ":n" }, .null }}, .literal = "SELECT id FROM t WHERE (id IN (1, 2, 5) OR id > 6) ORDER BY id DESC LIMIT NULL OFFSET 1" },
                } },
                // In this form, the first variable is the offset.
                .{ .sql = "SELECT DISTINCT id > ? FROM t ORDER BY 1 LIMIT ?, ?", .runs = &.{
                    .{ .bindings = &.{ .{ .{ .number = 1 }, two }, .{ .{ .number = 2 }, one }, .{ .{ .number = 3 }, nine } }, .literal = "SELECT DISTINCT id > 2 FROM t ORDER BY 1 LIMIT 1, 9" },
                } },
                // It is a value, and not the number of a column.
                .{ .sql = "SELECT id, -id FROM t ORDER BY ?1, id", .runs = &.{
                    .{ .bindings = &.{.{ .{ .number = 1 }, two }}, .literal = "SELECT id, -id FROM t ORDER BY 2 + 0, id" },
                } },
                .{ .sql = "SELECT a, b FROM k WHERE b = ? AND a > ?", .runs = &.{
                    .{ .bindings = &.{ .{ .{ .number = 1 }, one }, .{ .{ .number = 2 }, .{ .text = "y" } } }, .literal = "SELECT a, b FROM k WHERE b = 1 AND a > 'y'" },
                } },
            };
            var seen: Seen = .{};
            try compare(arena, space, sqlite3, "known.db", opened.db, &cases, &seen);
            // The other two are refused in both forms.
            try testing.expectEqualDeep(Seen{ .with_rows = seen.with_rows, .without_rows = seen.without_rows, .refused = 2, .same_as_literal = seen.with_rows + seen.without_rows }, seen);
            try testing.expect(seen.with_rows > 20);
        }
    }.run);
}

test "variables: a GROUP BY and a HAVING take the values of variables" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "known.db", query_tests.known_tables);
            var opened: Opened = undefined;
            try opened.init(space, "known.db");
            defer opened.deinit();
            const cases = [_]Case{
                .{ .sql = "SELECT id % ?1, count(*) FROM t GROUP BY id % ?1 HAVING count(*) > ?2", .runs = &.{
                    .{ .bindings = &.{ .{ .{ .number = 1 }, two }, .{ .{ .number = 2 }, zero } }, .literal = "SELECT id % 2, count(*) FROM t GROUP BY id % 2 HAVING count(*) > 0" },
                    .{ .bindings = &.{.{ .{ .number = 2 }, one }}, .literal = "SELECT id % 2, count(*) FROM t GROUP BY id % 2 HAVING count(*) > 1" },
                    .{ .bindings = &.{.{ .{ .number = 1 }, nine }}, .literal = "SELECT id % 9, count(*) FROM t GROUP BY id % 9 HAVING count(*) > 1" },
                } },
                // It is a value, and not the number of a column.
                .{ .sql = "SELECT id, count(*) FROM t GROUP BY ?1", .runs = &.{
                    .{ .bindings = &.{.{ .{ .number = 1 }, one }}, .literal = "SELECT id, count(*) FROM t GROUP BY 1 + 0" },
                } },
                // This limits the rowid before there are groups.
                .{ .sql = "SELECT id, count(*) FROM t GROUP BY id HAVING id >= :v", .runs = &.{
                    .{ .bindings = &.{.{ .{ .name = ":v" }, two }}, .literal = "SELECT id, count(*) FROM t GROUP BY id HAVING id >= 2" },
                    .{ .bindings = &.{.{ .{ .name = ":v" }, .{ .text = "a" } }}, .literal = "SELECT id, count(*) FROM t GROUP BY id HAVING id >= 'a'" },
                } },
            };
            var seen: Seen = .{};
            try compare(arena, space, sqlite3, "known.db", opened.db, &cases, &seen);
            try testing.expectEqualDeep(Seen{ .with_rows = 4, .without_rows = 2, .same_as_literal = 6 }, seen);
        }
    }.run);
}

test "variables: sqlite3 adds a column between two runs, and the second one has it" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            try create(arena, space, sqlite3, "live.db", "CREATE TABLE t(a, b);\nINSERT INTO t VALUES (1, 'x'), (2, 'y'), (3, 'z');\n");
            var opened: Opened = undefined;
            try opened.init(space, "live.db");
            defer opened.deinit();
            const all = try opened.db.prepare("SELECT *, ?2 FROM t WHERE a >= ?1");
            defer all.deinit();
            try all.bind(1, .{ .integer = 2 });
            try all.bind(2, .{ .text = .{ .bytes = "v" } });
            for ([_]struct { []const u8, usize, usize }{
                .{ "SELECT 1", 3, 2 },
                .{ "ALTER TABLE t ADD COLUMN c DEFAULT 'new'", 4, 2 },
                .{ "INSERT INTO t VALUES (4, 'w', 5)", 4, 3 },
                .{ "ALTER TABLE t DROP COLUMN b", 3, 3 },
                .{ "PRAGMA page_size = 512; VACUUM", 3, 3 },
                .{ "DROP TABLE t; CREATE TABLE t(z, y, x, a INTEGER PRIMARY KEY); INSERT INTO t VALUES (1, 2, 3, 4), (1, 2, 3, 1)", 5, 1 },
            }) |case| {
                errdefer std.debug.print("{s}\n", .{case[0]});
                const change, const column_count, const row_count = case;
                const result = try sqlite3.run(space, "live.db", &.{change}, .{});
                defer result.deinit(space.gpa);
                try testing.expect(result.term.success());
                var log: Io.Writer.Allocating = .init(arena);
                errdefer std.debug.print("{s}\n", .{log.written()});
                const expected = try statements.run(arena, space, sqlite3, "live.db", &.{.{ .sql = "SELECT *, 'v' FROM t WHERE a >= 2", .columns = column_count }}, &log.writer);
                try testing.expectEqual(null, expected[0].refusal);
                const outcome = try query_tests.collect(arena, try all.query());
                try testing.expectEqual(null, outcome.refusal);
                try testing.expectEqual(column_count, outcome.column_count);
                try testing.expectEqual(row_count, outcome.rows.len);
                try testing.expectEqualDeep(expected[0].rows, outcome.rows);
            }

            // The statement is refused while its table is not there, and keeps its values until then.
            for ([_][]const u8{ "ALTER TABLE t RENAME TO other", "ALTER TABLE other RENAME TO t" }, [_]bool{ false, true }) |change, is_there| {
                const result = try sqlite3.run(space, "live.db", &.{change}, .{});
                defer result.deinit(space.gpa);
                try testing.expect(result.term.success());
                if (!is_there) {
                    try testing.expectError(error.UnknownTable, all.query());
                    continue;
                }
                const outcome = try query_tests.collect(arena, try all.query());
                try testing.expectEqualDeep(&[_][]const statements.Value{&.{ .{ .integer = 1 }, .{ .integer = 2 }, .{ .integer = 3 }, .{ .integer = 4 }, .{ .text = "v" } }}, outcome.rows);
            }
        }
    }.run);
}

test "variables: a statement is refused for a variable as by sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions compute some parts at other times.
            if (is_old) return;
            try create(arena, space, sqlite3, "known.db", query_tests.known_tables);
            var opened: Opened = undefined;
            try opened.init(space, "known.db");
            defer opened.deinit();
            const failing = "abs(-9223372036854775808)";
            const with_one: []const Run = &.{.{ .bindings = &.{.{ .{ .number = 1 }, one }}, .literal = null }};
            const with_zero: []const Run = &.{.{ .bindings = &.{.{ .{ .number = 1 }, zero }}, .literal = null }};
            const without: []const Run = &.{.{ .bindings = &.{}, .literal = null }};
            var seen: Seen = .{};
            try compare(arena, space, sqlite3, "known.db", opened.db, &.{
                .{ .sql = "SELECT ?0", .runs = without },
                .{ .sql = "SELECT 1 FROM t LIMIT ?", .runs = without },
                .{ .sql = "SELECT 1 FROM t LIMIT 1 OFFSET :a", .runs = without },
                .{ .sql = "SELECT nope = ?", .runs = without },
                .{ .sql = "SELECT nope AND ? ISNULL", .runs = without },
                .{ .sql = "SELECT ? 1", .runs = without },
                // With a number in the place of the variable, the other side would not be computed.
                .{ .sql = "SELECT ?1 OR " ++ failing, .runs = with_one },
                .{ .sql = "SELECT ?1 AND " ++ failing, .runs = with_zero },
                .{ .sql = "SELECT 5 IN (5, 6, ?1, " ++ failing ++ ")", .runs = with_one },
                .{ .sql = "SELECT 1 FROM empty WHERE a = ?1 AND ?1 = " ++ failing, .runs = with_one },
            }, &seen);
            try testing.expectEqualDeep(Seen{ .refused = 10 }, seen);
            seen = .{};
            try compare(arena, space, sqlite3, "known.db", opened.db, &.{
                .{ .sql = "SELECT nope = ? AND 0", .runs = with_one },
                .{ .sql = "SELECT 1 WHERE ?1 OR " ++ failing, .runs = with_one },
                .{ .sql = "SELECT 1 FROM t WHERE ?1 AND " ++ failing, .runs = with_zero },
                .{ .sql = "SELECT 1 FROM t WHERE id = ?1 AND id > 5 AND id < " ++ failing, .runs = with_one },
                .{ .sql = "SELECT coalesce(?1, " ++ failing ++ "), CASE ?1 WHEN 1 THEN 2 ELSE " ++ failing ++ " END", .runs = with_one },
            }, &seen);
            try testing.expectEqualDeep(Seen{ .with_rows = 3, .without_rows = 2 }, seen);
        }
    }.run);
}

/// A statement with variables in the places of some of its constants.
const Replaced = struct { sql: []const u8, bindings: []const Binding };

/// Replaces about three quarters of the constants for which a variable with the same value means the same.
fn replaceConstants(arena: Allocator, random: std.Random, sql: []const u8) !Replaced {
    var out: Io.Writer.Allocating = .init(arena);
    var bindings: std.ArrayList(Binding) = .empty;
    var highest: usize = 0;
    var copied: usize = 0;
    var previous: [2][]const u8 = @splat("");
    var is_in_order = false;
    // sqlite3 compares the terms of a `GROUP BY` with the expressions around it, and a variable is not the same as a constant. So
    // beside one, only the constants of the `WHERE` and the `LIMIT` are replaced.
    const is_grouped = std.mem.find(u8, sql, " GROUP BY ") != null;
    var is_kept = is_grouped;
    // Whether a `-` belongs to the constant that comes next. `-(0.0)` is another value than `-?1` with 0.0.
    var has_sign = false;
    var tokenizer: azito.sql_token.Tokenizer = .{ .source = sql };
    while (try tokenizer.next()) |token| {
        const text = sql[token.start..token.end];
        defer {
            previous = .{ previous[1], text };
            has_sign = token.tag == .minus or (has_sign and (token.tag == .left_paren or token.tag == .plus));
        }
        if (std.mem.eql(u8, text, "ORDER")) is_in_order = true;
        if (std.mem.eql(u8, text, "LIMIT")) is_in_order = false;
        if (std.mem.eql(u8, text, "WHERE") or std.mem.eql(u8, text, "LIMIT")) is_kept = false;
        if (std.mem.eql(u8, text, "GROUP")) is_kept = true;
        if (is_kept) continue;
        const value: Value = switch (token.tag) {
            .number => number: {
                // The number of a column, a part of the constant with its sign, or a part of a type.
                if (is_in_order or has_sign or std.mem.eql(u8, previous[0], "VARCHAR")) continue;
                break :number (azito.sql_token.readNumber(arena, text, false) catch |err| switch (err) {
                    error.HexTooBig => continue,
                    else => |e| return e,
                }).value;
            },
            .quoted => if (text[0] == '\'') .{ .text = try std.mem.replaceOwned(u8, arena, text[1 .. text.len - 1], "''", "'") } else continue,
            .blob => blob: {
                const bytes = try arena.alloc(u8, (text.len - 3) / 2);
                break :blob .{ .blob = try std.fmt.hexToBytes(bytes, text[2 .. text.len - 1]) };
            },
            // `NOT NULL` is an operator, but not in `IS NOT NULL`.
            .word => if (std.mem.eql(u8, text, "NULL") and (!std.mem.eql(u8, previous[1], "NOT") or std.mem.eql(u8, previous[0], "IS"))) .null else continue,
            else => continue,
        };
        if (random.uintLessThan(u8, 4) == 0) continue;
        try out.writer.writeAll(sql[copied..token.start]);
        copied = token.end;
        const same: ?Binding = if (bindings.items.len > 0) bindings.items[random.uintLessThan(usize, bindings.items.len)] else null;
        if (same != null and isSame(same.?[1], value)) {
            // One variable in two places.
            switch (same.?[0]) {
                .number => |number| try out.writer.print("?{d}", .{number}),
                .name => |name| try out.writer.writeAll(name),
            }
            continue;
        }
        switch (random.uintLessThan(u8, 4)) {
            0 => {
                // Sometimes this leaves out a number.
                highest += 1 + random.uintLessThan(usize, 2);
                try out.writer.print("?{d}", .{highest});
                try bindings.append(arena, .{ .{ .number = highest }, value });
            },
            1 => {
                highest += 1;
                const name = try std.fmt.allocPrint(arena, ":v{d}", .{highest});
                try out.writer.writeAll(name);
                try bindings.append(arena, .{ if (random.boolean()) .{ .name = name } else .{ .number = highest }, value });
            },
            else => {
                highest += 1;
                try out.writer.writeAll("?");
                try bindings.append(arena, .{ .{ .number = highest }, value });
            },
        }
        // The next token could go on with the variable.
        if (token.end < sql.len and azito.sql_token.isWordByte(sql[token.end])) try out.writer.writeAll(" ");
    }
    try out.writer.writeAll(sql[copied..]);
    return .{ .sql = out.written(), .bindings = bindings.items };
}

fn isSame(a: Value, b: Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .null => true,
        .integer => |integer| integer == b.integer,
        .real => |real| @as(u64, @bitCast(real)) == @as(u64, @bitCast(b.real)),
        .text => |bytes| std.mem.eql(u8, bytes, b.text),
        .blob => |bytes| std.mem.eql(u8, bytes, b.blob),
    };
}

test "variables: the statements of every seed have the answers of sqlite3 with variables in the places of constants" {
    try forEach(struct {
        fn run(_: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions are lazy in other places, and read some numbers in another way.
            if (is_old) return;
            var seen: Seen = .{};
            var variable_count: usize = 0;
            for (0..seeds.count) |seed| {
                errdefer std.debug.print("seed: {d}\n", .{seed});
                var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                var prng: std.Random.DefaultPrng = .init(seed);
                const random = prng.random();
                const script = try query_gen.generate(arena, seed);
                try create(arena, space, sqlite3, "seed.db", script.setup);
                var opened: Opened = undefined;
                try opened.init(space, "seed.db");
                defer opened.deinit();
                const cases = try arena.alloc(Case, script.queries.len);
                for (cases, script.queries) |*case, query| {
                    const replaced = try replaceConstants(arena, random, query.sql);
                    variable_count += replaced.bindings.len;
                    // First with other values, of which nothing may be left later.
                    const others = [_]Value{ .null, zero, one, two, .{ .real = 0.5 }, .{ .text = "abc" }, .{ .text = "1" }, .{ .blob = "1" } };
                    const bindings = try arena.dupe(Binding, replaced.bindings);
                    for (bindings) |*binding| binding[1] = others[random.uintLessThan(usize, others.len)];
                    case.* = .{ .sql = replaced.sql, .is_ordered = query.is_ordered, .runs = try arena.dupe(Run, &.{
                        .{ .bindings = bindings, .literal = null },
                        .{ .bindings = replaced.bindings, .literal = query.sql },
                    }) };
                }
                try compare(arena, space, sqlite3, "seed.db", opened.db, cases, &seen);
            }
            errdefer std.debug.print("{any}, {d} variables\n", .{ seen, variable_count });
            try testing.expectEqual(2 * query_gen.query_count * seeds.count, seen.with_rows + seen.without_rows + seen.refused);
            // The comparison means little if some kinds of results never come up.
            try testing.expect(variable_count > 2 * query_gen.query_count * seeds.count);
            try testing.expect(seen.same_as_literal > query_gen.query_count * seeds.count / 2);
            try testing.expect(seen.with_rows > 20 * seeds.count);
            try testing.expect(seen.without_rows > 5 * seeds.count);
            try testing.expect(seen.refused > 3 * seeds.count);
            try testing.expect(seen.refused_once <= seeds.count / 5);
            try testing.expect(seen.with_open_row <= seeds.count / 50);
        }
    }.run);
}
