//! Tests that compare the values and refusals of `azito.evaluate` with those of the real sqlite3.
//!
//! sqlite3 writes each value into a table with `INSERT INTO ... SELECT`. In the SQL that `statements.zig` puts around
//! a `SELECT`, sqlite3 would look up collations that the expression alone does not need.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;
const azito = @import("azito");
const oracle = @import("sqlite3.zig");
const seeds = @import("seeds.zig");
const statements = @import("statements.zig");
const writeValue = @import("compare_tests.zig").writeValue;
const Workspace = @import("workspace.zig").Workspace;
const evaluate = azito.evaluate;
const Value = azito.record.Value;

/// A table called `t`. Its first column is always `k INTEGER PRIMARY KEY`, which counts the rows from 1.
pub const Table = struct {
    /// What follows the first column in the definition, each with a name, a type, and a collation.
    columns: []const [2][]const u8,
    /// The values before they are converted by the columns.
    rows: []const []const Value,

    pub fn definitionSql(self: Table, arena: Allocator) ![]const u8 {
        var out: Io.Writer.Allocating = .init(arena);
        try out.writer.writeAll("CREATE TABLE t(k INTEGER PRIMARY KEY");
        for (self.columns) |column| try out.writer.print(", {s} {s}", .{ column[0], column[1] });
        try out.writer.writeAll(")");
        return out.written();
    }
};

const Error = evaluate.PrepareError || evaluate.Error;

/// What azito finds for one expression.
const Outcome = union(enum) {
    /// For each row, the value and whether a `WHERE` keeps the row.
    rows: []const Row,
    refused: Error,

    const Row = struct { value: Value, is_kept: bool };
};

/// How many times each kind of result came up.
const Seen = struct {
    /// By the type of the value.
    values: std.EnumArray(std.meta.Tag(Value), usize) = .initFill(0),
    kept: usize = 0,
    dropped: usize = 0,
    /// The names of the errors.
    refused: std.StringArrayHashMapUnmanaged(usize) = .empty,
    /// By the outermost operator of the expressions with a value.
    kinds: std.EnumArray(std.meta.Tag(evaluate.Expression), usize) = .initFill(0),
};

/// An expression to compare.
const Case = struct {
    source: []const u8,
    /// Whether to compare it as the condition of a `WHERE` too. sqlite3 computes some parts of one earlier than azito, so
    /// a part that is refused then would make a difference.
    has_condition: bool = true,
    /// The values of `?1`, `?2`, and so on.
    variables: []const Value = &.{},
};

/// Compares `cases` on every row of `table`. Returns what azito found for each of them.
fn compare(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, table: Table, cases: []const Case, seen: *Seen) ![]const Outcome {
    var log: Io.Writer.Allocating = .init(arena);
    errdefer std.debug.print("{s}", .{log.written()});

    const table_sql = try table.definitionSql(arena);
    const definition = (try azito.create_table.parse(arena, table_sql)).?;
    const rows = try arena.alloc([]const Value, table.rows.len);
    var list: std.ArrayList(statements.Statement) = .empty;
    for ([_][]const u8{ table_sql, "CREATE TABLE answer(n, k, v)", "CREATE TABLE kept(n, k)" }) |sql| try list.append(arena, .{ .sql = sql, .columns = 0 });
    for (rows, table.rows, 1..) |*row, given, k| {
        const converted = try arena.alloc(Value, 1 + given.len);
        converted[0] = .{ .integer = @intCast(k) };
        var insert: Io.Writer.Allocating = .init(arena);
        try insert.writer.print("INSERT INTO t VALUES ({d}", .{k});
        for (converted[1..], given, definition.columns[1..]) |*to, from, column| {
            to.* = try azito.convert.applyAffinity(arena, from, column.affinity);
            try insert.writer.writeAll(", ");
            try writeValue(&insert.writer, from);
        }
        try insert.writer.writeAll(")");
        row.* = converted;
        try list.append(arena, .{ .sql = insert.written(), .columns = 0 });
    }
    const first_case = list.items.len;

    for (cases, 0..) |case, n| {
        const parameters = try arena.alloc(statements.Parameter, case.variables.len);
        for (parameters, case.variables, 1..) |*parameter, value, number| parameter.* = .{ .name = try std.fmt.allocPrint(arena, "?{d}", .{number}), .value = value };
        try list.append(arena, .{ .sql = try std.fmt.allocPrint(arena, "INSERT INTO answer SELECT {d}, k, {s} FROM t", .{ n, case.source }), .columns = 0, .parameters = parameters });
        const condition = if (case.has_condition) case.source else "0";
        try list.append(arena, .{ .sql = try std.fmt.allocPrint(arena, "INSERT INTO kept SELECT {d}, k FROM t WHERE {s}", .{ n, condition }), .columns = 0, .parameters = parameters });
    }
    try list.append(arena, .{ .sql = "SELECT * FROM t ORDER BY k", .columns = 1 + table.columns.len });
    try list.append(arena, .{ .sql = "SELECT n, k, v FROM answer ORDER BY n, k", .columns = 3 });
    try list.append(arena, .{ .sql = "SELECT n, k FROM kept ORDER BY n, k", .columns = 2 });
    const answers = try statements.run(arena, space, sqlite3, ":memory:", list.items, &log.writer);
    for (answers[0..first_case]) |answer| try testing.expectEqual(null, answer.refusal);

    const stored, var values, var kept = .{ answers[answers.len - 3].rows, answers[answers.len - 2].rows, answers[answers.len - 1].rows };
    for (stored, rows) |expected, row| {
        for (expected, row) |one, value| try testing.expectEqualDeep(one, answerOf(value));
    }

    const outcomes = try arena.alloc(Outcome, cases.len);
    for (cases, outcomes, 0..) |case, *outcome, n| {
        const refusal = answers[first_case + 2 * n].refusal;
        errdefer std.debug.print("{s}\n{any}\nsource: {s}\nvariables: {any}\nrefusal: {?s}\n", .{ table_sql, rows, case.source, case.variables, refusal });
        var kind: std.meta.Tag(evaluate.Expression) = undefined;
        outcome.* = if (compute(arena, table_sql, &definition, case, rows, &kind)) |found| .{ .rows = found } else |err| .{ .refused = @errorCast(err) };
        switch (outcome.*) {
            .rows => |found| {
                errdefer std.debug.print("azito: {any}\n", .{found});
                try testing.expectEqual(null, refusal);
                try testing.expectEqual(null, answers[first_case + 2 * n + 1].refusal);
                seen.kinds.getPtr(kind).* += 1;
                for (found, 1..) |row, k| {
                    const number: statements.Value = .{ .integer = @intCast(n) };
                    const key: statements.Value = .{ .integer = @intCast(k) };
                    if (values.len == 0) return error.MissingAnswer;
                    try testing.expectEqualDeep(@as([]const statements.Value, &.{ number, key, answerOf(row.value) }), values[0]);
                    values = values[1..];
                    seen.values.getPtr(row.value).* += 1;
                    if (!case.has_condition) continue;
                    const is_kept = kept.len > 0 and std.meta.eql(kept[0][0], number) and std.meta.eql(kept[0][1], key);
                    try testing.expectEqual(is_kept, row.is_kept);
                    if (is_kept) kept = kept[1..];
                    (if (is_kept) &seen.kept else &seen.dropped).* += 1;
                }
            },
            .refused => |err| {
                errdefer std.debug.print("azito: {t}\n", .{err});
                const message = refusal orelse return error.NotRefused;
                const line = message[0 .. std.mem.findScalar(u8, message, '\n') orelse message.len];
                if (std.mem.find(u8, line, try reasonOf(err)) == null) return error.RefusedForAnotherReason;
                const entry = try seen.refused.getOrPutValue(arena, @errorName(err), 0);
                entry.value_ptr.* += 1;
                // The condition may still have an answer, because less of it is computed.
                while (kept.len > 0 and kept[0][0].integer == n) kept = kept[1..];
            },
        }
    }
    try testing.expectEqual(0, values.len);
    try testing.expectEqual(0, kept.len);
    return outcomes;
}

fn compute(
    arena: Allocator,
    table_sql: []const u8,
    definition: *const azito.create_table.Definition,
    case: Case,
    rows: []const []const Value,
    kind: *std.meta.Tag(evaluate.Expression),
) ![]const Outcome.Row {
    const entry: azito.schema.Entry = .{ .object = .{ .table = .{ .definition = definition.* } }, .name = "t", .table_name = "t", .root_page = 2, .sql = table_sql };
    const sql = try std.fmt.allocPrint(arena, "SELECT {s} FROM t", .{case.source});
    var reader: azito.sql_select.Reader = .init(arena, sql);
    // The sources have no mistake that these would find.
    const select = (reader.next() catch |err| std.debug.panic("cannot read {s}: {t}", .{ sql, err })).?;
    const query = azito.resolve.resolve(arena, &select, &.{entry}) catch |err| std.debug.panic("cannot resolve {s}: {t}", .{ sql, err });

    var preparer: evaluate.Preparer = .{ .arena = arena, .definitions = &.{definition}, .variables = case.variables };
    const expression = try preparer.prepare(&query.columns[0].expression);
    kind.* = expression;
    const results = try arena.alloc(Outcome.Row, rows.len);
    const needed = try arena.alloc(Value, preparer.columns.items.len);
    // The arena frees it.
    const budget = try arena.create(evaluate.Budget);
    budget.* = .{ .gpa = arena };
    const memory = try arena.create(evaluate.Memory);
    memory.* = .init(budget);
    for (results, rows) |*result, row| {
        for (needed, preparer.columns.items) |*value, source| value.* = row[
            switch (source) {
                .rowid => 0,
                .column => |column| column.index,
                .aggregate, .key => unreachable, // Only a statement with groups has these.
            }
        ];
        result.* = .{
            .value = try evaluate.evaluate(memory, &expression, needed),
            .is_kept = try evaluate.isTrue(memory, &expression, needed),
        };
    }
    return results;
}

fn answerOf(value: Value) statements.Value {
    return switch (value) {
        .null => .null,
        .integer => |integer| .{ .integer = integer },
        .real => |real| .{ .real = @bitCast(real) },
        .text => |bytes| .{ .text = bytes },
        .blob => |bytes| .{ .blob = bytes },
    };
}

/// What sqlite3 says where azito gives `err`.
pub fn reasonOf(err: Error) ![]const u8 {
    return switch (err) {
        error.UnknownFunction => "no such function: ",
        error.WrongArgumentCount => "wrong number of arguments to function ",
        error.HexTooBig => "hex literal too big: ",
        error.UnknownCollation => "no such collation sequence: ",
        error.MisusedAggregate => "misuse of aggregate",
        error.TooManyAggregates => " aggregate terms",
        error.IntegerOverflow => "integer overflow",
        error.InvalidEscape => "ESCAPE expression must be a single character",
        error.PatternTooLong => "LIKE or GLOB pattern too complex",
        error.TooBig => "string or blob too big",
        error.Unsupported => error.Unsupported,
        error.OutOfMemory => error.OutOfMemory,
    };
}

/// Runs `function` with each sqlite3. `is_old` tells whether it is older than the one that azito follows.
pub fn forEach(comptime function: fn (Allocator, Workspace, oracle.Sqlite3, is_old: bool) anyerror!void) !void {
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

const well_known: Table = .{
    .columns = &.{ .{ "i", "INT" }, .{ "s", "TEXT" }, .{ "x", "" }, .{ "c", "TEXT COLLATE NOCASE" } },
    .rows = &.{
        &.{ .{ .integer = 1 }, .{ .text = "1" }, .{ .integer = 1 }, .{ .text = "abc" } },
        &.{ .{ .integer = 2 }, .{ .text = "45" }, .{ .text = "1" }, .{ .text = "ABC" } },
        &.{ .null, .{ .text = "abc" }, .null, .{ .text = "abd" } },
    },
};

test "evaluate: well-known differences have the answers of sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            const yes: Value = .{ .integer = 1 };
            const no: Value = .{ .integer = 0 };
            const Known = struct { []const u8, [3]Value };
            const cases = [_]Known{
                .{ "i = '1'", .{ yes, no, .null } },
                .{ "i + 0 = '1'", .{ no, no, .null } },
                .{ "CAST(i AS INT) = '1'", .{ yes, no, .null } },
                .{ "s = 1", .{ yes, no, no } },
                .{ "s < 5", .{ yes, yes, no } },
                .{ "x = 1", .{ yes, no, .null } },
                .{ "x = '1'", .{ no, yes, .null } },
                .{ "c = 'ABC'", .{ yes, yes, no } },
                .{ "'ABC' = c", .{ yes, yes, no } },
                .{ "+c = 'ABC'", .{ yes, yes, no } },
                .{ "c || '' = 'ABC'", .{ no, yes, no } },
                .{ "c = 'ABC' COLLATE BINARY", .{ no, yes, no } },
                .{ "c IN ('ABC')", .{ yes, yes, no } },
                .{ "CASE c WHEN 'ABC' THEN 1 ELSE 0 END", .{ yes, yes, no } },
                .{ "NULL AND 0", @splat(no) },
                .{ "NULL OR 1", @splat(yes) },
                .{ "'1x' AND 1", @splat(yes) },
                .{ "'abc' AND 1", @splat(no) },
                .{ "CASE '1' WHEN 1 THEN 1 ELSE 0 END", @splat(no) },
                .{ "typeof(-'1')", @splat(.{ .text = "integer" }) },
                .{ "typeof(+'1')", @splat(.{ .text = "text" }) },
            };
            try expectKnown(arena, space, sqlite3, Known, &cases);
        }
    }.run);
}

fn expectKnown(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, comptime Known: type, known: []const Known) !void {
    const cases = try arena.alloc(Case, known.len);
    for (cases, known) |*case, one| case.* = .{ .source = one[0] };
    var seen: Seen = .{};
    for (try compare(arena, space, sqlite3, well_known, cases, &seen), known) |outcome, one| {
        errdefer std.debug.print("source: {s}\n", .{one[0]});
        for (outcome.rows, one[1]) |row, expected| try testing.expectEqualDeep(expected, row.value);
    }
}

/// `abs` of the smallest integer. sqlite3 refuses it, but only when it computes it.
const failing = "abs(-9223372036854775808)";
/// The same, but sqlite3 does not see that it is a constant.
const failing_with_column = "abs(-9223372036854775808 + 0 * k)";

test "evaluate: parts are computed, and refused, where sqlite3 does it" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions are lazy in other places.
            if (is_old) return;
            const answered = [_][]const u8{
                "CASE WHEN 1 THEN 5 ELSE " ++ failing ++ " END",
                "CASE WHEN 0 THEN " ++ failing ++ " WHEN i THEN 5 WHEN 1 THEN 6 WHEN " ++ failing ++ " THEN 7 END",
                "CASE 1 WHEN 1 THEN 5 WHEN " ++ failing_with_column ++ " THEN 6 END",
                "CASE WHEN 0 AND " ++ failing_with_column ++ " THEN 5 ELSE 6 END",
                "CASE WHEN i IS NULL OR 1.0 OR " ++ failing_with_column ++ " THEN 5 ELSE 6 END",
                "CASE WHEN (k = 0 AND " ++ failing ++ ") IS NOT TRUE THEN 5 ELSE 6 END",
                "CASE WHEN 0 BETWEEN 1 AND " ++ failing ++ " THEN 5 ELSE 6 END",
                failing ++ " AND 0",
                failing ++ " AND (1 AND false)",
                failing ++ " OR 2",
                failing ++ " OR 'a' NOTNULL",
                failing ++ " IN ()",
                "1 IN (1, " ++ failing ++ ")",
                "1 IN (1, 2, " ++ failing_with_column ++ ")",
                "'a' COLLATE nocase = 'A' COLLATE nope",
                "'a' IN ('a' COLLATE nope, 'b')",
                "'a' COLLATE nope",
                "1 OR 'a' = 'b' COLLATE nope",
                "0x10000000000000000 ISNULL",
                "1 OR 0x10000000000000000",
                "abs(0x10000000000000000) IN ()",
            };
            const refused = [_]struct { Error, []const u8 }{
                .{ error.IntegerOverflow, failing },
                .{ error.IntegerOverflow, "k = 0 AND " ++ failing },
                .{ error.IntegerOverflow, "k OR " ++ failing },
                .{ error.IntegerOverflow, "0 BETWEEN 1 AND " ++ failing },
                .{ error.IntegerOverflow, "1.0 OR " ++ failing },
                .{ error.IntegerOverflow, "2147483648 OR " ++ failing },
                .{ error.IntegerOverflow, "1_0 OR " ++ failing },
                .{ error.IntegerOverflow, failing ++ " AND NOT 1" },
                .{ error.IntegerOverflow, "1 IN (1, 2, " ++ failing ++ ")" },
                .{ error.IntegerOverflow, "NULL IN (k, 2, " ++ failing ++ ")" },
                .{ error.IntegerOverflow, "CASE NULL WHEN " ++ failing ++ " THEN 1 END" },
                .{ error.IntegerOverflow, "CASE WHEN NOT (NULL AND " ++ failing ++ ") THEN 1 END" },
                .{ error.IntegerOverflow, "'a' LIKE " ++ failing ++ " ESCAPE 'ab'" },
                .{ error.InvalidEscape, "NULL LIKE 'a' ESCAPE 'ab'" },
                // 100,000 bytes.
                .{ error.PatternTooLong, "'a' LIKE replace(replace(replace(replace('aaaaaaaaaa', 'a', 'bbbbbbbbbb'), 'b', 'cccccccccc'), 'c', 'dddddddddd'), 'd', 'eeeeeeeeee')" },
                .{ error.UnknownFunction, "nope(1)" },
                .{ error.UnknownFunction, "1 OR nope(1)" },
                .{ error.UnknownFunction, "CASE WHEN 1 THEN 2 ELSE nope(1) END" },
                .{ error.UnknownFunction, "0x10000000000000000 + nope(1)" },
                .{ error.UnknownFunction, "abs(nope(1), 2)" },
                .{ error.UnknownFunction, "nope(i) IN ()" },
                .{ error.WrongArgumentCount, "length()" },
                .{ error.WrongArgumentCount, "abs(*)" },
                .{ error.WrongArgumentCount, "nope(abs())" },
                .{ error.WrongArgumentCount, "'a' GLOB 'a' ESCAPE 'b'" },
                .{ error.HexTooBig, "0x10000000000000000" },
                .{ error.HexTooBig, "-0x8000000000000000" },
                .{ error.HexTooBig, "CASE WHEN 1 THEN 2 ELSE 0x10000000000000000 END" },
                .{ error.UnknownCollation, "'a' COLLATE nope = 'b'" },
                .{ error.UnknownCollation, "0 = ('a' COLLATE nope || 'b')" },
                .{ error.UnknownCollation, "'a' COLLATE nope IN ('a')" },
                .{ error.UnknownCollation, "0 BETWEEN 1 AND 'a' COLLATE nope" },
                .{ error.UnknownCollation, "CASE 1 WHEN 1 THEN 2 WHEN 3 COLLATE nope THEN 4 END" },
            };
            var cases: std.ArrayList(Case) = .empty;
            for (answered) |source| try cases.append(arena, .{ .source = source, .has_condition = false });
            for (refused) |one| try cases.append(arena, .{ .source = one[1], .has_condition = false });
            var seen: Seen = .{};
            const outcomes = try compare(arena, space, sqlite3, well_known, cases.items, &seen);
            for (outcomes[0..answered.len]) |outcome| try testing.expect(outcome == .rows);
            for (outcomes[answered.len..], refused) |outcome, one| {
                errdefer std.debug.print("source: {s}\n", .{one[1]});
                try testing.expectEqualDeep(Outcome{ .refused = one[0] }, outcome);
            }
        }
    }.run);
}

test "evaluate: coalesce, ifnull, nullif, min and max have the answers of sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            const one: Value = .{ .integer = 1 };
            const Known = struct { []const u8, [3]Value };
            try expectKnown(arena, space, sqlite3, Known, &.{
                .{ "coalesce(1, " ++ failing ++ ")", @splat(one) },
                .{ "coalesce(1, " ++ failing_with_column ++ ")", @splat(one) },
                .{ "ifnull(k, " ++ failing_with_column ++ ")", .{ one, .{ .integer = 2 }, .{ .integer = 3 } } },
                .{ "coalesce(i, x, 1, " ++ failing_with_column ++ ")", .{ one, .{ .integer = 2 }, one } },
                .{ "nullif(1, 1.0)", @splat(.null) },
                .{ "nullif(1, '1')", @splat(one) },
                .{ "nullif('a' COLLATE NOCASE, 'A')", @splat(.null) },
                .{ "nullif('ABC', c)", .{ .null, .null, .{ .text = "ABC" } } },
                .{ "nullif(i, '1')", .{ one, .{ .integer = 2 }, .null } },
                .{ "max(1, NULL)", @splat(.null) },
                .{ "min(i, 5)", .{ one, .{ .integer = 2 }, .null } },
                .{ "max('a', 'B' COLLATE NOCASE)", @splat(.{ .text = "B" }) },
                .{ "max('a', 'B' COLLATE NOCASE, 'C' COLLATE BINARY)", @splat(.{ .text = "C" }) },
                // A column without a written collation has BINARY, but the rowid has none.
                .{ "max(x, 'a', 'B' COLLATE NOCASE)", .{ .{ .text = "a" }, .{ .text = "a" }, .null } },
                .{ "max(k, 'a', 'B' COLLATE NOCASE)", @splat(.{ .text = "B" }) },
                .{ "max('B', +c)", .{ .{ .text = "B" }, .{ .text = "B" }, .{ .text = "B" } } },
                .{ "max('B', c || '')", .{ .{ .text = "abc" }, .{ .text = "B" }, .{ .text = "abd" } } },
                .{ "typeof(max(1, 1.0))", @splat(.{ .text = "integer" }) },
                .{ "typeof(max(1.0, 1))", @splat(.{ .text = "real" }) },
                .{ "typeof(min(1, 1.0))", @splat(.{ .text = "real" }) },
                .{ "typeof(min(1.0, 1))", @splat(.{ .text = "integer" }) },
            });
        }
    }.run);
}

test "evaluate: calls of coalesce, ifnull, nullif, min and max are refused as by sqlite3" {
    try forEach(struct {
        fn run(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, _: bool) !void {
            const refused = [_]struct { Error, []const u8 }{
                .{ error.WrongArgumentCount, "coalesce()" },
                .{ error.WrongArgumentCount, "coalesce(1)" },
                .{ error.WrongArgumentCount, "ifnull(1)" },
                .{ error.WrongArgumentCount, "ifnull(1, 2, 3)" },
                .{ error.WrongArgumentCount, "nullif(1)" },
                .{ error.WrongArgumentCount, "max()" },
                .{ error.WrongArgumentCount, "min(*)" },
                .{ error.UnknownFunction, "coalesce(1, nope(1))" },
                .{ error.HexTooBig, "coalesce(1, 0x10000000000000000)" },
                .{ error.HexTooBig, "max('a' COLLATE nope, 0x10000000000000000)" },
                .{ error.UnknownCollation, "max('a' COLLATE nope, 'b')" },
                .{ error.UnknownCollation, "nullif(1, 2 COLLATE nope)" },
                .{ error.UnknownCollation, "min(1, 'a' COLLATE nope, 'b' COLLATE NOCASE)" },
                .{ error.IntegerOverflow, "coalesce(NULL, " ++ failing ++ ")" },
                .{ error.IntegerOverflow, "ifnull(NULL, " ++ failing_with_column ++ ")" },
                .{ error.IntegerOverflow, "nullif(NULL, " ++ failing_with_column ++ ")" },
                .{ error.IntegerOverflow, "max(NULL, " ++ failing_with_column ++ ")" },
            };
            // Neither looks up the collation that does not exist.
            const answered = [_][]const u8{ "coalesce(1, 'a' COLLATE nope)", "max(s, 0 COLLATE nope)" };
            var cases: [refused.len + answered.len]Case = undefined;
            for (cases[0..refused.len], refused) |*case, one| case.* = .{ .source = one[1], .has_condition = false };
            for (cases[refused.len..], answered) |*case, source| case.* = .{ .source = source, .has_condition = false };
            var seen: Seen = .{};
            const outcomes = try compare(arena, space, sqlite3, well_known, &cases, &seen);
            for (outcomes[0..refused.len], refused) |outcome, one| {
                errdefer std.debug.print("source: {s}\n", .{one[1]});
                try testing.expectEqualDeep(Outcome{ .refused = one[0] }, outcome);
            }
            for (outcomes[refused.len..]) |outcome| try testing.expect(outcome == .rows);
        }
    }.run);
}

/// Makes a table with one row, and expressions for it.
pub const Generator = struct {
    arena: Allocator,
    random: std.Random,
    trouble: Trouble = .none,
    /// What an expression can use as a column. By default, those of `table`.
    columns: []const []const u8 = &(names ++ .{ "k", "rowid" }),
    /// Whether an expression without `trouble` can still be refused for the values that it gets.
    can_fail: bool = true,
    /// What `Trouble.computed` can put into an expression.
    failures: []const []const u8 = &(overflows ++ bad_escapes),

    pub const overflows = [_][]const u8{ failing, failing_with_column };
    pub const bad_escapes = [_][]const u8{ "'a' LIKE 'a' ESCAPE 'ab'", "a LIKE b ESCAPE ''" };

    /// What an expression can have that is refused. More than one kind would make it unclear what sqlite3 reports.
    pub const Trouble = enum { none, computed, unknown_function, argument_count, number, collation };

    const names = [_][]const u8{ "a", "b", "c", "d", "e" };
    const types = [_][]const u8{ "INT", "TEXT", "", "REAL", "NUMERIC", "BLOB", "VARCHAR(9)" };
    const collations = [_][]const u8{ "", "", "", " COLLATE nocase", " COLLATE NoCase", " COLLATE rtrim", " COLLATE binary" };
    const texts = [_][]const u8{ "1", "1", "2", "1.0", " 1", "1 ", "01", "1x", "-1", "0", "0.0", "1e0", "", "abc", "ABC", "Abc ", "abc ", "b", "a", "inf", "9007199254740993", "_", "%" };

    pub fn table(self: *Generator) !Table {
        const columns = try self.arena.alloc([2][]const u8, names.len);
        const row = try self.arena.alloc(Value, names.len);
        for (columns, row, names) |*column, *value, column_name| {
            column.* = .{ column_name, try std.mem.concat(self.arena, u8, &.{ self.pick(&types), self.pick(&collations) }) };
            value.* = self.cell();
        }
        return .{ .columns = columns, .rows = try self.arena.dupe([]const Value, &.{row}) };
    }

    pub fn cell(self: *Generator) Value {
        const reals = [_]f64{ 0, -0.0, 1, 1.5, -1, 0.1, 9007199254740992, 0x1p63, 1e300, std.math.inf(f64) };
        const integers = [_]i64{ 0, 1, 1, 2, -1, 10, 9007199254740993, std.math.maxInt(i64), std.math.minInt(i64) };
        return switch (self.random.uintLessThan(u8, 10)) {
            0 => .null,
            1, 2 => .{ .integer = integers[self.random.uintLessThan(usize, integers.len)] },
            3, 4 => .{ .real = reals[self.random.uintLessThan(usize, reals.len)] },
            5 => .{ .blob = self.pick(&texts) },
            else => .{ .text = self.pick(&texts) },
        };
    }

    fn case(self: *Generator) !Case {
        self.chooseTrouble();
        return .{ .source = try self.source(), .has_condition = self.trouble == .none };
    }

    /// The same expression with a variable in the place of each column of `table`.
    fn withVariables(self: *Generator, given: Case, variables: *const [names.len]Value) !Case {
        var changed = given;
        changed.variables = variables;
        // Every operand is in parentheses.
        for (names, [_][]const u8{ "(?1)", "(?2)", "(?3)", "(?4)", "(?5)" }) |name, variable| {
            changed.source = try std.mem.replaceOwned(u8, self.arena, changed.source, try std.fmt.allocPrint(self.arena, "({s})", .{name}), variable);
        }
        return changed;
    }

    /// Chooses what the expressions from here on can be refused for.
    pub fn chooseTrouble(self: *Generator) void {
        self.trouble = if (self.chance(1, 2)) .none else self.random.enumValue(Trouble);
    }

    /// The text of one expression.
    pub fn source(self: *Generator) ![]const u8 {
        var out: Io.Writer.Allocating = .init(self.arena);
        try self.expression(&out.writer, self.random.intRangeAtMost(usize, 1, 4));
        return out.written();
    }

    /// Writes an expression in parentheses.
    fn operand(self: *Generator, out: *Io.Writer, depth: usize) Io.Writer.Error!void {
        try out.writeAll("(");
        try self.expression(out, if (self.chance(1, 4)) 0 else depth - 1);
        try out.writeAll(")");
    }

    fn expression(self: *Generator, out: *Io.Writer, depth: usize) Io.Writer.Error!void {
        if (depth == 0) return self.leaf(out);
        switch (self.random.uintLessThan(u8, 26)) {
            0, 1 => {
                try out.writeAll(self.pick(&.{ "-", "+", "~", "NOT ", "NOT " }));
                try self.operand(out, depth);
            },
            2, 3 => {
                try self.operand(out, depth);
                try out.writeAll(self.pick(&.{
                    " ISNULL",      " NOTNULL",  " IS NULL",      " IS NOT NULL",              " IS TRUE",
                    " IS NOT TRUE", " IS FALSE", " IS NOT FALSE", " IS (true COLLATE nocase)",
                }));
            },
            4...8 => try self.infix(out, depth, &.{ " = ", " <> ", " < ", " <= ", " > ", " >= ", " IS ", " IS NOT ", " = " }),
            9...12 => try self.infix(out, depth, &.{ " AND ", " OR " }),
            13 => try self.infix(out, depth, &.{ " + ", " - ", " * ", " / ", " % ", " & ", " | ", " << ", " >> " }),
            14 => try self.infix(out, depth, &.{" || "}),
            15 => {
                try self.infix(out, depth, &.{ " LIKE ", " NOT LIKE ", " GLOB " });
            },
            16, 17 => {
                try self.infix(out, depth, &.{ " BETWEEN ", " NOT BETWEEN " });
                try out.writeAll(" AND ");
                try self.operand(out, depth);
            },
            18, 19 => {
                try self.operand(out, depth);
                const count = self.random.uintAtMost(usize, 4);
                // Whether sqlite3 computes what is beside a `NOT IN ()` cannot be told from the tree.
                const is_plain = count == 0 and self.trouble != .none;
                try out.writeAll(if (is_plain or self.chance(2, 3)) " IN (" else " NOT IN (");
                const has_constants = self.random.boolean();
                for (0..count) |i| {
                    if (i > 0) try out.writeAll(", ");
                    if (has_constants) try self.constant(out) else try self.operand(out, depth);
                }
                try out.writeAll(")");
            },
            20, 21 => {
                try out.writeAll("CASE");
                if (self.random.boolean()) {
                    try out.writeAll(" ");
                    try self.operand(out, depth);
                }
                for (0..self.random.intRangeAtMost(usize, 1, 3)) |_| {
                    try out.writeAll(" WHEN ");
                    try self.operand(out, depth);
                    try out.writeAll(" THEN ");
                    try self.operand(out, depth);
                }
                if (self.random.boolean()) {
                    try out.writeAll(" ELSE ");
                    try self.operand(out, depth);
                }
                try out.writeAll(" END");
            },
            22 => {
                // sqlite3 computes a constant with a function below a `COLLATE` early, even if it is not needed.
                if (self.trouble != .computed and self.random.boolean()) {
                    try self.operand(out, depth);
                    return out.writeAll(self.pick(&.{ " COLLATE nocase", " COLLATE rtrim", " COLLATE BINARY" }));
                }
                try out.writeAll("CAST(");
                try self.operand(out, depth);
                try out.print(" AS {s})", .{self.pick(&types)});
            },
            else => {
                const function = while (true) {
                    const function = azito.functions.table[self.random.uintLessThan(usize, azito.functions.table.len)];
                    // The others are refused only for values that are much longer than those made here.
                    if (self.can_fail or !std.mem.eql(u8, function.name, "abs")) break function;
                };
                // A `DISTINCT` changes nothing in these.
                try out.print("{s}({s}", .{ function.name, self.pick(&.{ "", "", "", "", "DISTINCT " }) });
                for (0..self.random.intRangeAtMost(usize, function.min_arguments, @min(function.max_arguments, 4))) |i| {
                    if (i > 0) try out.writeAll(", ");
                    try self.operand(out, depth);
                }
                try out.writeAll(")");
            },
        }
    }

    fn infix(self: *Generator, out: *Io.Writer, depth: usize, operators: []const []const u8) !void {
        try self.operand(out, depth);
        try out.writeAll(self.pick(operators));
        try self.operand(out, depth);
    }

    fn leaf(self: *Generator, out: *Io.Writer) !void {
        if (self.chance(1, 5)) switch (self.trouble) {
            .none => {},
            .computed => return out.writeAll(self.pick(self.failures)),
            .unknown_function => return out.writeAll(self.pick(&.{ "nope(1)", "abs(nope(a))", "nope()" })),
            .argument_count => return out.writeAll(self.pick(&.{ "length()", "abs(1, a)", "abs(round())", "coalesce(a)", "nullif(1)", "max()" })),
            .number => return out.writeAll(self.pick(&.{ "0x10000000000000000", "-0x8000000000000000" })),
            .collation => return out.writeAll(self.pick(&.{ "'a' COLLATE nope", "a COLLATE nope" })),
        };
        if (self.chance(3, 5)) return out.writeAll(self.pick(self.columns));
        try self.constant(out);
    }

    fn constant(self: *Generator, out: *Io.Writer) !void {
        switch (self.random.uintLessThan(u8, 4)) {
            0 => try out.print("'{s}'", .{self.pick(&texts)}),
            1 => try out.writeAll(self.pick(&.{
                "NULL", "NULL", "true", "false", "x'31'", "x'616263'", "x''",              "0x1",                 "1_0",                 "0_0",                  "00", "2147483647", "2147483648",
                "1.0",  "0.0",  "-0.0", "1.5",   "1e999", "0.1",       "9007199254740993", "9223372036854775807", "9223372036854775808", "-9223372036854775808",
            })),
            else => try out.writeAll(self.pick(&.{ "0", "1", "1", "2", "-1", "5" })),
        }
    }

    fn chance(self: *Generator, numerator: u8, denominator: u8) bool {
        return self.random.uintLessThan(u8, denominator) < numerator;
    }

    fn pick(self: *Generator, from: []const []const u8) []const u8 {
        return from[self.random.uintLessThan(usize, from.len)];
    }
};

test "evaluate: random expressions on tables with one row have the answers of sqlite3" {
    try forEach(struct {
        fn run(seen_arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, is_old: bool) !void {
            // Older versions are lazy in other places, and read some numbers in another way.
            if (is_old) return;
            const per_seed = 300;
            var totals: Seen = .{};
            for (0..seeds.count) |seed| {
                errdefer std.debug.print("seed: {d}\n", .{seed});
                var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                var prng: std.Random.DefaultPrng = .init(seed);
                var generator: Generator = .{ .arena = arena, .random = prng.random() };
                const table = try generator.table();
                const cases = try arena.alloc(Case, 2 * per_seed);
                for (cases[0..per_seed]) |*case| case.* = try generator.case();
                var variables: [Generator.names.len]Value = undefined;
                for (&variables) |*value| value.* = generator.cell();
                for (cases[per_seed..], cases[0..per_seed]) |*case, given| case.* = try generator.withVariables(given, &variables);
                var seen: Seen = .{};
                _ = try compare(arena, space, sqlite3, table, cases, &seen);
                for (&totals.values.values, seen.values.values) |*total, count| total.* += count;
                for (&totals.kinds.values, seen.kinds.values) |*total, count| total.* += count;
                totals.kept += seen.kept;
                totals.dropped += seen.dropped;
                for (seen.refused.keys(), seen.refused.values()) |name, count| {
                    const entry = try totals.refused.getOrPutValue(seen_arena, name, 0);
                    entry.value_ptr.* += count;
                }
            }
            // The comparison means little if some kinds of results never come up.
            errdefer {
                std.debug.print("{any}\n{any}\nkept {d}, dropped {d}\n", .{ totals.values.values, totals.kinds.values, totals.kept, totals.dropped });
                for (totals.refused.keys(), totals.refused.values()) |name, count| std.debug.print("{s}: {d}\n", .{ name, count });
            }
            for (totals.values.values) |count| try testing.expect(count > seeds.count);
            for (totals.kinds.values) |count| try testing.expect(count > seeds.count);
            try testing.expect(totals.kept > 20 * seeds.count);
            try testing.expect(totals.dropped > 20 * seeds.count);
            for ([_]Error{ error.IntegerOverflow, error.InvalidEscape, error.UnknownFunction, error.WrongArgumentCount, error.HexTooBig, error.UnknownCollation }) |err| {
                try testing.expect((totals.refused.get(@errorName(err)) orelse 0) > seeds.count);
            }
        }
    }.run);
}
