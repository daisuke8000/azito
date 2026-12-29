//! Tests that compare the operators of `azito.arithmetic` with the answers of the real sqlite3.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;
const azito = @import("azito");
const convert_tests = @import("convert_tests.zig");
const oracle = @import("sqlite3.zig");
const seeds = @import("seeds.zig");
const statements = @import("statements.zig");
const answerOf = convert_tests.answerOf;
const writeValue = @import("compare_tests.zig").writeValue;
const Workspace = @import("workspace.zig").Workspace;
const Binary = azito.arithmetic.Binary;
const Unary = azito.arithmetic.Unary;
const Value = azito.record.Value;

const Operator = union(enum) {
    unary: Unary,
    binary: Binary,

    fn sql(self: Operator) []const u8 {
        return switch (self) {
            .unary => |op| switch (op) {
                .plus => "+",
                .minus => "-",
                .bit_not => "~",
            },
            .binary => |op| switch (op) {
                .add => "+",
                .subtract => "-",
                .multiply => "*",
                .divide => "/",
                .remainder => "%",
                .bit_and => "&",
                .bit_or => "|",
                .shift_left => "<<",
                .shift_right => ">>",
                .concat => "||",
            },
        };
    }
};

const unary_ops = std.enums.values(Unary);
const binary_ops = std.enums.values(Binary);

fn binaryAnswer(arena: Allocator, op: Binary, a: Value, b: Value) !Value {
    return azito.arithmetic.binary(arena, op, a, b, azito.arithmetic.default_max_len);
}

/// Whether versions before 3.55 can give another answer than `actual`, the answer of azito to an
/// operator on `operands`.
fn dependsOnVersion(op: Operator, operands: []const Value, actual: Value) bool {
    // This gives back the value as it is.
    if (op == .unary and op.unary == .plus) return false;
    const is_concat = op == .binary and op.binary == .concat;
    for (operands) |operand| switch (operand) {
        .null, .integer => {},
        // The old versions write fewer digits.
        .real => if (is_concat) return true,
        .text, .blob => |text| {
            if (is_concat) continue;
            // They do not end a number at a NUL, treat the sign of 0 in another way, and can round many digits in another way.
            if (std.mem.findScalar(u8, text, 0) != null or text.len > 15) return true;
            if (actual == .real and actual.real == 0) return true;
            // They do not know the word `inf`.
            if (std.math.isInf(azito.convert.toReal(operand))) return true;
        },
    };
    return false;
}

/// An operator written out in SQL, and the same one for azito.
const Case = struct {
    sql: []const u8,
    a: Value,
    op: Binary,
    b: Value,
    expected: Value,
};

const max: Value = .{ .integer = std.math.maxInt(i64) };
const min: Value = .{ .integer = std.math.minInt(i64) };
const infinity: Value = .{ .real = std.math.inf(f64) };

const cases = [_]Case{
    .{ .sql = "9223372036854775807 + 1", .a = max, .op = .add, .b = .{ .integer = 1 }, .expected = .{ .real = 9.2233720368547758e+18 } },
    .{ .sql = "-9223372036854775808 / -1", .a = min, .op = .divide, .b = .{ .integer = -1 }, .expected = .{ .real = 9.2233720368547758e+18 } },
    .{ .sql = "-9223372036854775808 % -1", .a = min, .op = .remainder, .b = .{ .integer = -1 }, .expected = .{ .integer = 0 } },
    .{ .sql = "7/0", .a = .{ .integer = 7 }, .op = .divide, .b = .{ .integer = 0 }, .expected = .null },
    .{ .sql = "7%0", .a = .{ .integer = 7 }, .op = .remainder, .b = .{ .integer = 0 }, .expected = .null },
    .{ .sql = "7.0/0", .a = .{ .real = 7 }, .op = .divide, .b = .{ .integer = 0 }, .expected = .null },
    .{ .sql = "7.5%2", .a = .{ .real = 7.5 }, .op = .remainder, .b = .{ .integer = 2 }, .expected = .{ .real = 1 } },
    .{ .sql = "-7%3", .a = .{ .integer = -7 }, .op = .remainder, .b = .{ .integer = 3 }, .expected = .{ .integer = -1 } },
    .{ .sql = "'12abc'+1", .a = .{ .text = "12abc" }, .op = .add, .b = .{ .integer = 1 }, .expected = .{ .integer = 13 } },
    .{ .sql = "'0x10'+0", .a = .{ .text = "0x10" }, .op = .add, .b = .{ .integer = 0 }, .expected = .{ .integer = 0 } },
    .{ .sql = "'1_000'+0", .a = .{ .text = "1_000" }, .op = .add, .b = .{ .integer = 0 }, .expected = .{ .integer = 1 } },
    .{ .sql = "'1e2'+0", .a = .{ .text = "1e2" }, .op = .add, .b = .{ .integer = 0 }, .expected = .{ .real = 100 } },
    .{ .sql = "'abc'+0", .a = .{ .text = "abc" }, .op = .add, .b = .{ .integer = 0 }, .expected = .{ .integer = 0 } },
    .{ .sql = "'9223372036854775808'+0", .a = .{ .text = "9223372036854775808" }, .op = .add, .b = .{ .integer = 0 }, .expected = .{ .real = 9.2233720368547758e+18 } },
    .{ .sql = "1e999 - 1e999", .a = infinity, .op = .subtract, .b = infinity, .expected = .null },
    // `Inf` is infinity only from 3.55 on.
    .{ .sql = "'Inf'+0", .a = .{ .text = "Inf" }, .op = .add, .b = .{ .integer = 0 }, .expected = infinity },
    .{ .sql = "'-inf'%7", .a = .{ .text = "-inf" }, .op = .remainder, .b = .{ .integer = 7 }, .expected = .{ .real = 0 } },
    .{ .sql = "'Infinity'+0", .a = .{ .text = "Infinity" }, .op = .add, .b = .{ .integer = 0 }, .expected = .{ .integer = 0 } },
    .{ .sql = "1 << 64", .a = .{ .integer = 1 }, .op = .shift_left, .b = .{ .integer = 64 }, .expected = .{ .integer = 0 } },
    .{ .sql = "1 << -1", .a = .{ .integer = 1 }, .op = .shift_left, .b = .{ .integer = -1 }, .expected = .{ .integer = 0 } },
    .{ .sql = "1 >> -1", .a = .{ .integer = 1 }, .op = .shift_right, .b = .{ .integer = -1 }, .expected = .{ .integer = 2 } },
    .{ .sql = "-1 >> 64", .a = .{ .integer = -1 }, .op = .shift_right, .b = .{ .integer = 64 }, .expected = .{ .integer = -1 } },
    .{ .sql = "x'4142' || x'43'", .a = .{ .blob = "AB" }, .op = .concat, .b = .{ .blob = "C" }, .expected = .{ .text = "ABC" } },
};

test "arithmetic: well-known differences have the answers of sqlite3" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}", .{log.written()});

            var list: [cases.len + 3]statements.Statement = undefined;
            for (list[0..cases.len], cases) |*statement, case| {
                statement.* = .{ .sql = try std.mem.concat(arena, u8, &.{ "SELECT ", case.sql }), .columns = 1 };
            }
            list[cases.len..].* = .{
                convert_tests.version_query,
                .{ .sql = "SELECT ~1.9", .columns = 1 },
                .{ .sql = "SELECT typeof(x'4142' || x'43')", .columns = 1 },
            };
            const answers = try statements.run(arena, space, sqlite3, ":memory:", &list, &log.writer);
            for (list, answers) |statement, answer| {
                errdefer std.debug.print("{s}\nrefusal: {?s}\n", .{ statement.sql, answer.refusal });
                try testing.expectEqual(null, answer.refusal);
            }
            const is_old = try convert_tests.isOld(answers[cases.len]);
            for (cases, answers[0..cases.len]) |case, answer| {
                errdefer std.debug.print("{s}\n", .{case.sql});
                const actual = try binaryAnswer(arena, case.op, case.a, case.b);
                try testing.expectEqualDeep(answerOf(case.expected), answerOf(actual));
                if (is_old and dependsOnVersion(.{ .binary = case.op }, &.{ case.a, case.b }, actual)) continue;
                try testing.expectEqualDeep(@as([]const []const statements.Value, &.{&.{answerOf(actual)}}), answer.rows);
            }

            const inverted = azito.arithmetic.unary(.bit_not, .{ .real = 1.9 });
            try testing.expectEqualDeep(Value{ .integer = -2 }, inverted);
            try testing.expectEqualDeep(answerOf(inverted), answers[cases.len + 1].rows[0][0]);
            const joined = try binaryAnswer(arena, .concat, .{ .blob = "AB" }, .{ .blob = "C" });
            try testing.expectEqualStrings(@tagName(joined), answers[cases.len + 2].rows[0][0].text);
        }
    }.run);
}

/// Which results the comparisons led to, so that they cannot pass without trying the hard ones.
const Seen = struct {
    /// By the operator and the types of the two values and of the answer.
    results: std.StaticBitSet(binary_ops.len * 5 * 5 * 5) = .empty,
    /// The operators that gave a real number for two integers, because the answer does not fit.
    overflowed: std.EnumSet(Binary) = .empty,

    const Tag = std.meta.Tag(Value);

    fn add(self: *Seen, op: Binary, a: Tag, b: Tag, answer: Tag) void {
        self.results.set(index(op, a, b, answer));
        if (a == .integer and b == .integer and answer == .real) self.overflowed.insert(op);
    }

    fn index(op: Binary, a: Tag, b: Tag, answer: Tag) usize {
        return ((@as(usize, @backingInt(op)) * 5 + @backingInt(a)) * 5 + @backingInt(b)) * 5 + @backingInt(answer);
    }

    fn expectOverflows(self: Seen) !void {
        for ([_]Binary{ .add, .subtract, .multiply, .divide }) |op| {
            errdefer std.debug.print("never overflowed: {t}\n", .{op});
            try testing.expect(self.overflowed.contains(op));
        }
    }

    fn expectAll(self: Seen) !void {
        for (binary_ops) |op| {
            const answers: []const Tag = switch (op) {
                .add, .subtract, .multiply => &.{ .integer, .real },
                .divide, .remainder => &.{ .integer, .real, .null },
                .bit_and, .bit_or, .shift_left, .shift_right => &.{.integer},
                .concat => &.{.text},
            };
            for ([_]Tag{ .integer, .real, .text, .blob }) |a| {
                for ([_]Tag{ .integer, .real, .text, .blob }) |b| {
                    for (answers) |answer| {
                        // A real number never gives an integer here.
                        const is_calculation = answers.len > 1;
                        if (is_calculation and answer == .integer and (a == .real or b == .real)) continue;
                        // Only the smallest integer and -1 give this, which `expectOverflows` is for.
                        if ((op == .divide or op == .remainder) and answer == .real and a == .integer and b == .integer) continue;
                        errdefer std.debug.print("never seen: {t} {t} {t} gives {t}\n", .{ a, op, b, answer });
                        try testing.expect(self.results.isSet(index(op, a, b, answer)));
                    }
                }
                errdefer std.debug.print("never seen: {t} {t} NULL\n", .{ a, op });
                try testing.expect(self.results.isSet(index(op, a, .null, .null)));
                try testing.expect(self.results.isSet(index(op, .null, a, .null)));
            }
        }
    }
};

/// Compares every unary operator on each of `values`, and every binary operator on all pairs of them.
fn checkValues(space: Workspace, sqlite3: oracle.Sqlite3, values: []const Value, seen: *Seen) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var log: Io.Writer.Allocating = .init(arena);
    errdefer std.debug.print("{s}", .{log.written()});

    var setup: Io.Writer.Allocating = .init(arena);
    // The column has no type, so it keeps the values as they are.
    try setup.writer.writeAll("CREATE TABLE t(id INTEGER PRIMARY KEY, v)");
    for (values, 0..) |value, i| {
        try setup.writer.print(";\nINSERT INTO t VALUES ({d}, ", .{i});
        try writeValue(&setup.writer, value);
        try setup.writer.writeByte(')');
    }
    var singles: Io.Writer.Allocating = .init(arena);
    try singles.writer.writeAll("SELECT v");
    for (unary_ops) |op| try singles.writer.print(", {s}v", .{(Operator{ .unary = op }).sql()});
    try singles.writer.writeAll(" FROM t ORDER BY id");
    var pairs: Io.Writer.Allocating = .init(arena);
    for (binary_ops, 0..) |op, i| {
        try pairs.writer.print("{s} a.v {s} b.v", .{ if (i == 0) "SELECT" else ",", (Operator{ .binary = op }).sql() });
    }
    try pairs.writer.writeAll(" FROM t a, t b ORDER BY a.id, b.id");

    const answers = try statements.run(arena, space, sqlite3, ":memory:", &.{
        convert_tests.version_query,
        .{ .sql = setup.written(), .columns = 0 },
        .{ .sql = singles.written(), .columns = 1 + unary_ops.len },
        .{ .sql = pairs.written(), .columns = binary_ops.len },
    }, &log.writer);
    for (answers) |answer| {
        errdefer std.debug.print("refusal: {?s}\n", .{answer.refusal});
        try testing.expectEqual(null, answer.refusal);
    }
    const is_old = try convert_tests.isOld(answers[0]);

    try testing.expectEqual(values.len, answers[2].rows.len);
    for (values, answers[2].rows) |value, row| {
        try testing.expectEqualDeep(answerOf(value), row[0]);
        for (unary_ops, row[1..]) |op, expected| {
            errdefer std.debug.print("{t} {any}\n", .{ op, value });
            const actual = azito.arithmetic.unary(op, value);
            if (is_old and dependsOnVersion(.{ .unary = op }, &.{value}, actual)) continue;
            try testing.expectEqualDeep(expected, answerOf(actual));
        }
    }

    try testing.expectEqual(values.len * values.len, answers[3].rows.len);
    for (answers[3].rows, 0..) |row, i| {
        const a = values[i / values.len];
        const b = values[i % values.len];
        for (binary_ops, row) |op, expected| {
            errdefer std.debug.print("{any} {t} {any}\n", .{ a, op, b });
            const actual = try binaryAnswer(arena, op, a, b);
            seen.add(op, a, b, actual);
            if (is_old and dependsOnVersion(.{ .binary = op }, &.{ a, b }, actual)) continue;
            try testing.expectEqualDeep(expected, answerOf(actual));
        }
    }
}

/// Integers where an answer starts or stops to fit in 64 bits, or where a shift changes its way.
const edge_integers = [_]i64{
    std.math.minInt(i64),     std.math.minInt(i64) + 1, std.math.minInt(i64) + 2,
    std.math.minInt(i64) / 2, -3037000500,              -(1 << 32),
    -65,                      -64,                      -63,
    -2,                       -1,                       0,
    1,                        2,                        63,
    64,                       65,                       1 << 31,
    1 << 32,                  3037000499,               3037000500,
    (1 << 53) + 1,            1 << 62,                  std.math.maxInt(i64) / 2,
    std.math.maxInt(i64) - 1, std.math.maxInt(i64),
};

test "arithmetic: numbers near the limits have the answers of sqlite3 in every type" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            var values: std.ArrayList(Value) = .empty;
            for (edge_integers) |integer| {
                try values.append(arena_state.allocator(), .{ .integer = integer });
                try values.append(arena_state.allocator(), .{ .real = @floatFromInt(integer) });
                try values.append(arena_state.allocator(), .{ .text = try std.fmt.allocPrint(arena_state.allocator(), "{d}", .{integer}) });
            }
            // One past each limit.
            for ([_][]const u8{ "9223372036854775808", "-9223372036854775809" }) |text| {
                try values.append(arena_state.allocator(), .{ .text = text });
            }
            for ([_]f64{ -0.0, std.math.inf(f64), -std.math.inf(f64) }) |real| {
                try values.append(arena_state.allocator(), .{ .real = real });
            }
            for ([_][]const u8{ "Inf", " -iNF", "+inf\x00x", "Inf ", "Infinity", "NaN" }) |word| {
                try values.append(arena_state.allocator(), .{ .text = word });
                try values.append(arena_state.allocator(), .{ .blob = word });
            }
            var seen: Seen = .{};
            try checkValues(space, sqlite3, values.items, &seen);
            try seen.expectOverflows();
            // Infinity minus infinity, and infinity times 0.
            for ([_]Binary{ .add, .subtract, .multiply }) |op| {
                try testing.expect(seen.results.isSet(Seen.index(op, .real, .real, .null)));
            }
        }
    }.run);
}

/// How many values each seed makes. Every operator is tried on all pairs of them.
const value_count = 24;

fn seededValue(generator: convert_tests.Generator) !Value {
    const random = generator.random;
    const integer = switch (random.uintLessThan(u8, 14)) {
        // Counts for a shift, and divisors.
        0...3 => random.intRangeAtMost(i64, -70, 70),
        // The product of two of these is near a limit.
        4, 5 => random.intRangeAtMost(i64, 3037000490, 3037000510) * @as(i64, if (random.boolean()) 1 else -1),
        // Pairs of these overflow with every operator that can, also with `/`.
        6, 7 => ([_]i64{ std.math.minInt(i64), std.math.maxInt(i64), -1, 1 })[random.uintLessThan(usize, 4)],
        8 => return .{ .text = ([_][]const u8{ "Inf", "-inf", "\t+INF", "Inf\x00", "inf ", "Infinity" })[random.uintLessThan(usize, 6)] },
        else => return generator.value(),
    };
    return switch (random.uintLessThan(u8, 4)) {
        0, 1 => .{ .integer = integer },
        2 => .{ .real = @floatFromInt(integer) },
        else => .{ .text = try std.fmt.allocPrint(generator.arena, "{d}", .{integer}) },
    };
}

test "arithmetic: seeded pairs have the answers of sqlite3 with every operator" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var seen: Seen = .{};
            for (0..seeds.count) |seed| {
                errdefer std.debug.print("seed {d}\n", .{seed});
                var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
                defer arena_state.deinit();
                var prng: std.Random.DefaultPrng = .init(seed);
                const generator: convert_tests.Generator = .{ .arena = arena_state.allocator(), .random = prng.random() };
                var values: [value_count]Value = undefined;
                for (&values) |*value| value.* = try seededValue(generator);
                try checkValues(space, sqlite3, &values, &seen);
            }
            try seen.expectAll();
            try seen.expectOverflows();
        }
    }.run);
}

/// A limit far below the usual one, so that the texts around it are small.
const small_limit = 100;

test "arithmetic: concatenation is refused at the same length as by sqlite3" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const marker = "azito-answer";
            const letters: [small_limit]u8 = @splat('a');
            for ([_]struct { Value, Value, bool }{
                .{ .{ .text = letters[0..60] }, .{ .text = letters[0..40] }, true },
                .{ .{ .text = letters[0..60] }, .{ .text = letters[0..41] }, false },
                .{ .{ .blob = letters[0..60] }, .{ .blob = letters[0..41] }, false },
                .{ .{ .text = &letters }, .{ .text = "" }, true },
                .{ .{ .text = "" }, .{ .blob = &letters }, true },
                .{ .{ .text = letters[0..97] }, .{ .integer = -12 }, true },
                .{ .{ .text = letters[0..98] }, .{ .integer = -12 }, false },
                .{ .{ .real = 1.5 }, .{ .text = letters[0..98] }, false },
                .{ .{ .text = &letters }, .null, true },
                // The limit counts bytes, not characters.
                .{ .{ .text = letters[0..99] }, .{ .text = "é" }, false },
            }) |case| {
                const a, const b, const fits = case;
                errdefer std.debug.print("{any} and {any}\n", .{ a, b });
                // Under the limit, sqlite3 would refuse the literals themselves, so store the values before it is set.
                var setup: Io.Writer.Allocating = .init(arena);
                try setup.writer.writeAll("CREATE TABLE t(a, b); INSERT INTO t VALUES (");
                try writeValue(&setup.writer, a);
                try setup.writer.writeAll(", ");
                try writeValue(&setup.writer, b);
                try setup.writer.writeAll(")");
                const result = try sqlite3.run(space, ":memory:", &.{
                    setup.written(),
                    std.fmt.comptimePrint(".limit length {d}", .{small_limit}),
                    ".print " ++ marker,
                    "SELECT ifnull(length(CAST(a || b AS BLOB)), 'null') FROM t",
                }, .{});
                defer result.deinit(space.gpa);
                errdefer std.debug.print("{s}{s}", .{ result.stdout, result.stderr });

                const actual = azito.arithmetic.binary(arena, .concat, a, b, small_limit) catch |err| {
                    try testing.expectEqual(error.TooBig, err);
                    try testing.expect(!fits);
                    try testing.expect(!result.term.success());
                    try testing.expect(std.mem.find(u8, result.stderr, "string or blob too big") != null);
                    continue;
                };
                try testing.expect(fits);
                try testing.expect(result.term.success());
                const expected = if (actual == .null) "null" else try std.fmt.allocPrint(arena, "{d}", .{actual.text.len});
                // Some versions write a line for `.limit` too.
                const start = std.mem.find(u8, result.stdout, marker ++ "\n") orelse return error.UnexpectedOutput;
                try testing.expectEqualStrings(expected, std.mem.trimEnd(u8, result.stdout[start + marker.len + 1 ..], "\n"));
            }
        }
    }.run);
}
