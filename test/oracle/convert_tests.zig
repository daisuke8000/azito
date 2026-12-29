//! Tests that compare the conversions of `azito.convert` with the answers of the real sqlite3.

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
const Affinity = azito.create_table.Affinity;
const Value = azito.record.Value;

const Conversion = union(enum) {
    /// Storing the value in a column.
    column: Affinity,
    /// `CAST` to the type with this name.
    cast: []const u8,

    fn affinity(self: Conversion) Affinity {
        return switch (self) {
            .column => |of_column| of_column,
            .cast => |name| .ofType(name),
        };
    }

    fn answer(self: Conversion, arena: Allocator, value: Value) !Value {
        return switch (self) {
            .column => |of_column| azito.convert.applyAffinity(arena, value, of_column),
            .cast => azito.convert.cast(arena, value, self.affinity()),
        };
    }
};

/// A conversion written out in SQL, and the same one for azito.
const Case = struct {
    sql: []const u8,
    value: Value,
    conversion: Conversion,
    expected: Value,
};

const cases = [_]Case{
    .{ .sql = "CAST('12abc' AS INTEGER)", .value = .{ .text = "12abc" }, .conversion = .{ .cast = "INTEGER" }, .expected = .{ .integer = 12 } },
    .{ .sql = "CAST('1e3' AS INTEGER)", .value = .{ .text = "1e3" }, .conversion = .{ .cast = "INTEGER" }, .expected = .{ .integer = 1 } },
    .{ .sql = "CAST(9.9e18 AS INTEGER)", .value = .{ .real = 9.9e18 }, .conversion = .{ .cast = "INTEGER" }, .expected = .{ .integer = std.math.maxInt(i64) } },
    .{ .sql = "CAST('9223372036854775808' AS INTEGER)", .value = .{ .text = "9223372036854775808" }, .conversion = .{ .cast = "INTEGER" }, .expected = .{ .integer = std.math.maxInt(i64) } },
    .{ .sql = "CAST('1.0' AS NUMERIC)", .value = .{ .text = "1.0" }, .conversion = .{ .cast = "NUMERIC" }, .expected = .{ .integer = 1 } },
    .{ .sql = "CAST('1e3' AS NUMERIC)", .value = .{ .text = "1e3" }, .conversion = .{ .cast = "NUMERIC" }, .expected = .{ .integer = 1000 } },
    .{ .sql = "CAST('abc' AS REAL)", .value = .{ .text = "abc" }, .conversion = .{ .cast = "REAL" }, .expected = .{ .real = 0 } },
    // 0 before 3.55.
    .{ .sql = "CAST('-Inf' AS REAL)", .value = .{ .text = "-Inf" }, .conversion = .{ .cast = "REAL" }, .expected = .{ .real = -std.math.inf(f64) } },
    .{ .sql = "CAST(' inf' AS NUMERIC)", .value = .{ .text = " inf" }, .conversion = .{ .cast = "NUMERIC" }, .expected = .{ .real = std.math.inf(f64) } },
    .{ .sql = "CAST('Inf' AS INTEGER)", .value = .{ .text = "Inf" }, .conversion = .{ .cast = "INTEGER" }, .expected = .{ .integer = 0 } },
    .{ .sql = "CAST('Infinity' AS REAL)", .value = .{ .text = "Infinity" }, .conversion = .{ .cast = "REAL" }, .expected = .{ .real = 0 } },
    // The name of the type has INT in it.
    .{ .sql = "CAST(1 AS FLOATING POINT)", .value = .{ .integer = 1 }, .conversion = .{ .cast = "FLOATING POINT" }, .expected = .{ .integer = 1 } },
    .{ .sql = "CAST('1' AS)", .value = .{ .text = "1" }, .conversion = .{ .cast = "" }, .expected = .{ .integer = 1 } },
    .{ .sql = "1e15 || ''", .value = .{ .real = 1e15 }, .conversion = .{ .column = .text }, .expected = .{ .text = "1000000000000000.0" } },
    .{ .sql = "1e-5 || ''", .value = .{ .real = 1e-5 }, .conversion = .{ .column = .text }, .expected = .{ .text = "1.0e-05" } },
    .{ .sql = "-0.0 || ''", .value = .{ .real = -0.0 }, .conversion = .{ .column = .text }, .expected = .{ .text = "0.0" } },
};

test "convert: well-known differences have the answers of sqlite3" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}", .{log.written()});

            var list: [cases.len + 1]statements.Statement = undefined;
            list[cases.len] = version_query;
            for (list[0..cases.len], cases) |*statement, case| {
                statement.* = .{ .sql = try std.mem.concat(arena, u8, &.{ "SELECT ", case.sql }), .columns = 1 };
            }
            const answers = try statements.run(arena, space, sqlite3, ":memory:", &list, &log.writer);
            const is_old = try isOld(answers[cases.len]);
            for (cases, answers[0..cases.len]) |case, answer| {
                errdefer std.debug.print("{s}\nrefusal: {?s}\n", .{ case.sql, answer.refusal });
                const actual = try case.conversion.answer(arena, case.value);
                try testing.expectEqualDeep(answerOf(case.expected), answerOf(actual));
                try testing.expectEqual(null, answer.refusal);
                if (is_old and dependsOnVersion(case.value, case.conversion, actual)) continue;
                try testing.expectEqualDeep(@as([]const []const statements.Value, &.{&.{answerOf(actual)}}), answer.rows);
            }
        }
    }.run);
}

pub const version_query: statements.Statement = .{ .sql = "SELECT sqlite_version()", .columns = 1 };

/// Whether the version is before 3.55, whose conversions azito follows.
pub fn isOld(answer: statements.Answer) !bool {
    return !try oracle.atLeastVersion(answer.rows[0][0].text, 3, 55);
}

/// Whether versions before 3.55 can give another answer than `actual`, the answer of azito.
fn dependsOnVersion(value: Value, conversion: Conversion, actual: Value) bool {
    switch (value) {
        .null, .integer => return false,
        // The old versions write fewer digits, and store -0.0 and the smallest integer in another type.
        .real => |real| return switch (conversion.affinity()) {
            .text, .blob => actual != .real,
            .integer, .numeric, .real => conversion == .column and (real == 0 or real == -0x1p63),
        },
        .text, .blob => |text| {
            if (value == .blob and conversion == .column) return false;
            switch (conversion.affinity()) {
                .text, .blob => return false,
                .integer, .numeric, .real => {},
            }
            // They do not end a number at a NUL, treat the sign of 0 in another way, and can round many digits in another way.
            // They do not know the word `inf`.
            if (std.mem.findScalar(u8, text, 0) != null) return true;
            return switch (actual) {
                .real => |real| real == 0 or std.math.isInf(real) or text.len > 15,
                .integer => (conversion == .column or conversion.affinity() == .numeric) and text.len > 15,
                .null, .text, .blob => false,
            };
        },
    }
}

pub fn answerOf(value: Value) statements.Value {
    return switch (value) {
        .null => .null,
        .integer => |integer| .{ .integer = integer },
        .real => |real| .{ .real = @bitCast(real) },
        .text => |bytes| .{ .text = bytes },
        .blob => |bytes| .{ .blob = bytes },
    };
}

/// How many values each seed makes. Each goes through every column and every `CAST` of the seed.
const value_count = 40;
/// How many type names each seed makes for `CAST`, after those in `plain_types`.
const made_type_count = 6;
/// One name for each affinity, so that every seed tries them all.
const plain_types = [_][]const u8{ "INTEGER", "TEXT", "BLOB", "REAL", "NUMERIC" };

/// Makes numbers near the places where conversions change, and text that is a number or almost one.
pub const Generator = struct {
    arena: Allocator,
    random: std.Random,

    pub fn value(self: Generator) !Value {
        return switch (self.random.uintLessThan(u8, 20)) {
            0 => .null,
            1...3 => .{ .integer = self.integer() },
            4...8 => .{ .real = self.real() },
            9...16 => .{ .text = try self.text() },
            else => .{ .blob = try self.text() },
        };
    }

    fn integer(self: Generator) i64 {
        const edges = [_]i64{ 0, 1 << 51, -(1 << 51), 1 << 53, -(1 << 53), std.math.maxInt(i64), std.math.minInt(i64) };
        // Any number of bits is equally likely.
        const base = if (self.random.boolean()) edges[self.random.uintLessThan(usize, edges.len)] else self.random.int(i64) >> self.random.int(u6);
        return base +| self.random.intRangeAtMost(i64, -2, 2);
    }

    /// Never NaN, because sqlite3 has no such value.
    fn real(self: Generator) f64 {
        const near: f64 = @floatFromInt(self.integer());
        return switch (self.random.uintLessThan(u8, 8)) {
            0, 1 => near,
            2 => near + 0.5,
            3 => std.math.nextAfter(f64, near, if (self.random.boolean()) std.math.inf(f64) else -std.math.inf(f64)),
            4 => ([_]f64{ -0.0, 5e-324, std.math.floatMax(f64), std.math.inf(f64), -std.math.inf(f64) })[self.random.uintLessThan(usize, 5)],
            // A short decimal number.
            5, 6 => @as(f64, @floatFromInt(self.random.intRangeAtMost(i32, -99_999, 99_999))) * std.math.pow(f64, 10, @floatFromInt(self.random.intRangeAtMost(i32, -12, 20))),
            else => {
                const any: f64 = @bitCast(self.random.int(u64));
                return if (std.math.isNan(any)) 0.0 else any;
            },
        };
    }

    fn text(self: Generator) ![]const u8 {
        var out: Io.Writer.Allocating = .init(self.arena);
        const writer = &out.writer;
        try self.maybe(writer, 6, &.{ " ", "\t", "\n", "\x0b", "\x0c", "\r", "  ", "\u{a0}" });
        try self.maybe(writer, 3, &.{ "-", "-", "+", "+-", "- " });
        switch (self.random.uintLessThan(u8, 8)) {
            0, 1 => try writer.print("{d}", .{self.integer()}),
            2 => try writer.writeAll(([_][]const u8{ "0", "00", "9223372036854775807", "9223372036854775808", "9223372036854775809", "18446744073709551615" })[self.random.uintLessThan(usize, 6)]),
            3 => {}, // No digits before the point, or none at all.
            4 => {
                try writer.splatByteAll('0', self.random.uintLessThan(usize, 24));
                try self.digits(writer, 5);
            },
            5, 6 => try self.digits(writer, 5),
            else => try self.digits(writer, 30),
        }
        if (self.random.uintLessThan(u8, 5) < 2) {
            try writer.writeByte('.');
            switch (self.random.uintLessThan(u8, 4)) {
                0 => try writer.splatByteAll('0', self.random.uintLessThan(usize, 24)),
                1 => try self.digits(writer, 25),
                else => try self.digits(writer, 4),
            }
        }
        if (self.random.uintLessThan(u8, 3) == 0) {
            try writer.writeByte(if (self.random.boolean()) 'e' else 'E');
            try self.maybe(writer, 2, &.{ "-", "+" });
            switch (self.random.uintLessThan(u8, 8)) {
                0 => {},
                1 => try writer.print("{d}", .{self.random.intRangeAtMost(u16, 280, 345)}),
                2 => try self.digits(writer, 25),
                else => try writer.print("{d}", .{self.random.uintLessThan(u8, 22)}),
            }
        }
        try self.maybe(writer, 6, &.{ " ", "\n ", "\t" });
        try self.maybe(writer, 4, &.{ "\x00", "\x001", "\x00a", "a", "e", ".", "_1", "x10", " 1", "é", "\u{1f600}", "\xff" });
        return out.written();
    }

    /// Writes one of `pieces`, but only one time in `chance`.
    fn maybe(self: Generator, writer: *Io.Writer, chance: u8, pieces: []const []const u8) !void {
        if (self.random.uintLessThan(u8, chance) == 0) try writer.writeAll(pieces[self.random.uintLessThan(usize, pieces.len)]);
    }

    fn digits(self: Generator, writer: *Io.Writer, max: usize) !void {
        for (0..self.random.intRangeAtMost(usize, 1, max)) |_| try writer.writeByte('0' + self.random.uintLessThan(u8, 10));
    }

    /// A type name that can have the parts of several affinities. No word of it is a keyword of SQL.
    fn typeName(self: Generator) ![]const u8 {
        const parts = [_][]const u8{ "INT", "CHAR", "CLOB", "TEXT", "BLOB", "REAL", "FLOA", "DOUB", "ANY", "IN_T", "x", "y" };
        var out: Io.Writer.Allocating = .init(self.arena);
        for (0..self.random.uintLessThan(usize, 3)) |i| {
            if (i > 0) try out.writer.writeByte(' ');
            for (0..self.random.intRangeAtMost(usize, 1, 2)) |_| {
                for (parts[self.random.uintLessThan(usize, parts.len)]) |byte| {
                    try out.writer.writeByte(if (self.random.boolean()) std.ascii.toLower(byte) else byte);
                }
            }
        }
        // Only a type with a name can have these.
        if (out.written().len > 0) try self.maybe(&out.writer, 3, &.{ "(10)", "(10, -5)" });
        return out.written();
    }
};

/// Which conversions the seeds led to, so that the comparison cannot pass without trying the hard ones.
const Seen = struct {
    /// By whether it is a `CAST`, the affinity, and the types before and after.
    results: std.StaticBitSet(2 * 5 * 5 * 5) = .empty,

    fn add(self: *Seen, conversion: Conversion, before: std.meta.Tag(Value), after: std.meta.Tag(Value)) void {
        self.results.set(index(conversion == .cast, conversion.affinity(), before, after));
    }

    fn index(is_cast: bool, affinity: Affinity, before: std.meta.Tag(Value), after: std.meta.Tag(Value)) usize {
        return ((@as(usize, @intFromBool(is_cast)) * 5 + @backingInt(affinity)) * 5 + @backingInt(before)) * 5 + @backingInt(after);
    }

    fn expectAll(self: Seen) !void {
        const Tag = std.meta.Tag(Value);
        const Want = struct { bool, Affinity, Tag, []const Tag };
        for ([_]Want{
            .{ false, .integer, .text, &.{ .integer, .real, .text } },
            .{ false, .numeric, .text, &.{ .integer, .real, .text } },
            .{ false, .real, .text, &.{ .real, .text } },
            .{ false, .integer, .real, &.{ .integer, .real } },
            .{ false, .real, .integer, &.{.real} },
            .{ false, .text, .integer, &.{.text} },
            .{ false, .text, .real, &.{.text} },
            .{ false, .numeric, .blob, &.{.blob} },
            .{ false, .blob, .integer, &.{.integer} },
            .{ true, .integer, .text, &.{.integer} },
            .{ true, .integer, .real, &.{.integer} },
            .{ true, .integer, .blob, &.{.integer} },
            .{ true, .numeric, .text, &.{ .integer, .real } },
            .{ true, .numeric, .blob, &.{ .integer, .real } },
            .{ true, .numeric, .real, &.{.real} },
            .{ true, .real, .text, &.{.real} },
            .{ true, .real, .integer, &.{.real} },
            .{ true, .text, .real, &.{.text} },
            .{ true, .text, .blob, &.{.text} },
            .{ true, .blob, .real, &.{.blob} },
            .{ true, .blob, .text, &.{.blob} },
            .{ true, .blob, .null, &.{.null} },
        }) |want| {
            const is_cast, const affinity, const before, const results = want;
            for (results) |after| {
                errdefer std.debug.print("never seen: cast {}, {t}, {t} to {t}\n", .{ is_cast, affinity, before, after });
                try testing.expect(self.results.isSet(index(is_cast, affinity, before, after)));
            }
        }
    }
};

test "convert: seeded values have the answers of sqlite3 in every column and CAST" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var seen: Seen = .{};
            for (0..seeds.count) |seed| {
                errdefer std.debug.print("seed {d}\n", .{seed});
                try checkValues(space, sqlite3, seed, &seen);
            }
            try seen.expectAll();
        }
    }.run);
}

fn checkValues(space: Workspace, sqlite3: oracle.Sqlite3, seed: u64, seen: *Seen) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var log: Io.Writer.Allocating = .init(arena);
    errdefer std.debug.print("{s}", .{log.written()});

    var prng: std.Random.DefaultPrng = .init(seed);
    const generator: Generator = .{ .arena = arena, .random = prng.random() };

    // First the columns of the table, then the casts.
    const affinities = comptime std.enums.values(Affinity);
    var conversions: [affinities.len + plain_types.len + made_type_count]Conversion = undefined;
    for (conversions[0..affinities.len], affinities) |*conversion, affinity| conversion.* = .{ .column = affinity };
    for (conversions[affinities.len..], 0..) |*conversion, i| {
        conversion.* = .{ .cast = if (i < plain_types.len) plain_types[i] else try generator.typeName() };
    }

    var setup: Io.Writer.Allocating = .init(arena);
    // The column `v` has no type, so it keeps the value as it is.
    try setup.writer.writeAll("CREATE TABLE t(id INTEGER PRIMARY KEY, v");
    for (affinities) |affinity| try setup.writer.print(", c_{t} {t}", .{ affinity, affinity });
    try setup.writer.writeByte(')');
    var values: [value_count]Value = undefined;
    for (&values, 0..) |*value, i| {
        value.* = try generator.value();
        try setup.writer.print(";\nINSERT INTO t VALUES ({d}", .{i});
        for (0..1 + affinities.len) |_| {
            try setup.writer.writeAll(", ");
            try writeValue(&setup.writer, value.*);
        }
        try setup.writer.writeByte(')');
    }

    var query: Io.Writer.Allocating = .init(arena);
    try query.writer.writeAll("SELECT v");
    for (conversions) |conversion| switch (conversion) {
        .column => |affinity| try query.writer.print(", c_{t}", .{affinity}),
        .cast => |name| try query.writer.print(", CAST(v AS {s})", .{name}),
    };
    try query.writer.writeAll(" FROM t ORDER BY id");
    const answers = try statements.run(arena, space, sqlite3, ":memory:", &.{
        version_query,
        .{ .sql = setup.written(), .columns = 0 },
        .{ .sql = query.written(), .columns = 1 + conversions.len },
    }, &log.writer);
    // Neither side refuses any value or type.
    for (answers) |answer| {
        errdefer std.debug.print("refusal: {?s}\n", .{answer.refusal});
        try testing.expectEqual(null, answer.refusal);
    }
    const is_old = try isOld(answers[0]);

    try testing.expectEqual(value_count, answers[2].rows.len);
    for (values, answers[2].rows) |value, row| {
        try testing.expectEqualDeep(answerOf(value), row[0]);
        for (conversions, row[1..]) |conversion, expected| {
            errdefer std.debug.print("{any}: {t} {t} {s}\n", .{ value, conversion, conversion.affinity(), if (conversion == .cast) conversion.cast else "" });
            const actual = try conversion.answer(arena, value);
            seen.add(conversion, value, actual);
            if (is_old and dependsOnVersion(value, conversion, actual)) continue;
            try testing.expectEqualDeep(expected, answerOf(actual));
        }
    }
}
