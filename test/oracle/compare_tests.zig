//! Tests that compare the order of two values in `azito.compare` with the answers of the real sqlite3.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Order = std.math.Order;
const testing = std.testing;
const azito = @import("azito");
const oracle = @import("sqlite3.zig");
const seeds = @import("seeds.zig");
const statements = @import("statements.zig");
const Workspace = @import("workspace.zig").Workspace;
const Collation = azito.compare.Collation;
const Value = azito.record.Value;

const Operator = enum {
    less,
    equal,
    greater,
    is,

    /// The answer of azito to `a <operator> b`.
    fn answer(self: Operator, a: Value, b: Value, collation: Collation) statements.Value {
        if (self != .is and (a == .null or b == .null)) return .null;
        const order = azito.compare.order(a, b, collation);
        return .{ .integer = @intFromBool(switch (self) {
            .less => order == .lt,
            .equal, .is => order == .eq,
            .greater => order == .gt,
        }) };
    }
};

fn refusalOf(arena: Allocator, collation: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "no such collation sequence: {s}", .{collation});
}

/// A comparison written out in SQL, and the same one for azito.
const Case = struct {
    sql: []const u8,
    a: Value,
    operator: Operator,
    b: Value,
    collation: []const u8 = "BINARY",
    /// null if the collation is refused.
    expected: ?bool,
};

const max_integer: Value = .{ .integer = std.math.maxInt(i64) };

const cases = [_]Case{
    .{ .sql = "9007199254740993 = 9007199254740992.0", .a = .{ .integer = 9007199254740993 }, .operator = .equal, .b = .{ .real = 9007199254740992.0 }, .expected = false },
    .{ .sql = "9007199254740993 > 9007199254740992.0", .a = .{ .integer = 9007199254740993 }, .operator = .greater, .b = .{ .real = 9007199254740992.0 }, .expected = true },
    .{ .sql = "9223372036854775807 < 9223372036854775808.0", .a = max_integer, .operator = .less, .b = .{ .real = 9223372036854775808.0 }, .expected = true },
    .{ .sql = "'é' = 'É' COLLATE NOCASE", .a = .{ .text = "é" }, .operator = .equal, .b = .{ .text = "É" }, .collation = "NOCASE", .expected = false },
    .{ .sql = "'a'||char(9) = 'a' COLLATE RTRIM", .a = .{ .text = "a\t" }, .operator = .equal, .b = .{ .text = "a" }, .collation = "RTRIM", .expected = false },
    .{ .sql = "'a  ' = 'a' COLLATE RTRIM", .a = .{ .text = "a  " }, .operator = .equal, .b = .{ .text = "a" }, .collation = "RTRIM", .expected = true },
    .{ .sql = "'ab' < 'B' COLLATE NOCASE", .a = .{ .text = "ab" }, .operator = .less, .b = .{ .text = "B" }, .collation = "NOCASE", .expected = true },
    // With NOCASE, only the lengths count after a NUL that both have at the same place.
    .{ .sql = "'a'||char(0)||'b' = 'A'||char(0)||'c' COLLATE NOCASE", .a = .{ .text = "a\x00b" }, .operator = .equal, .b = .{ .text = "A\x00c" }, .collation = "NOCASE", .expected = true },
    .{ .sql = "'a'||char(0)||'bb' > 'a'||char(0)||'c' COLLATE NOCASE", .a = .{ .text = "a\x00bb" }, .operator = .greater, .b = .{ .text = "a\x00c" }, .collation = "NOCASE", .expected = true },
    .{ .sql = "x'61' = 'a'", .a = .{ .blob = "a" }, .operator = .equal, .b = .{ .text = "a" }, .expected = false },
    .{ .sql = "'a' = 'a' COLLATE nope", .a = .{ .text = "a" }, .operator = .equal, .b = .{ .text = "a" }, .collation = "nope", .expected = null },
    // The collation is refused even if it would not be used.
    .{ .sql = "1 < 2 COLLATE nope", .a = .{ .integer = 1 }, .operator = .less, .b = .{ .integer = 2 }, .collation = "nope", .expected = null },
};

test "compare: well-known differences have the answers of sqlite3" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}", .{log.written()});

            var list: [cases.len]statements.Statement = undefined;
            for (&list, cases) |*statement, case| {
                statement.* = .{ .sql = try std.mem.concat(arena, u8, &.{ "SELECT ", case.sql }), .columns = 1 };
            }
            const answers = try statements.run(arena, space, sqlite3, ":memory:", &list, &log.writer);
            for (cases, answers) |case, answer| {
                errdefer std.debug.print("{s}\nrefusal: {?s}\n", .{ case.sql, answer.refusal });
                const collation = Collation.parse(case.collation) catch |err| {
                    try testing.expectEqual(error.UnknownCollation, err);
                    try testing.expectEqual(null, case.expected);
                    try testing.expectEqual(0, answer.rows.len);
                    try expectRefusal(try refusalOf(arena, case.collation), answer.refusal);
                    continue;
                };
                try testing.expectEqual(null, answer.refusal);
                const actual = case.operator.answer(case.a, case.b, collation);
                try testing.expectEqualDeep(statements.Value{ .integer = @intFromBool(case.expected.?) }, actual);
                try testing.expectEqualDeep(@as([]const []const statements.Value, &.{&.{actual}}), answer.rows);
            }
        }
    }.run);
}

/// The message has the line number before the reason, so look only at how it ends.
fn expectRefusal(expected: []const u8, actual: ?[]const u8) !void {
    const message = actual orelse return error.TestExpectedRefusal;
    if (!std.mem.endsWith(u8, message, expected)) return error.TestUnexpectedRefusal;
}

/// How many values each seed makes. All pairs of them are compared.
const value_count = 24;

/// The encodings of a database, which the seeds take in turn.
const encodings = [_]struct { pragma: []const u8, utf16: ?std.builtin.Endian }{
    .{ .pragma = "UTF-8", .utf16 = null },
    .{ .pragma = "UTF-16le", .utf16 = .little },
    .{ .pragma = "UTF-16be", .utf16 = .big },
};

/// Makes values that are often equal or almost equal.
const Generator = struct {
    arena: Allocator,
    random: std.Random,
    /// The numbers are at or next to one of these.
    bases: [3]i64,

    fn init(arena: Allocator, random: std.Random) Generator {
        var self: Generator = .{ .arena = arena, .random = random, .bases = undefined };
        for (&self.bases) |*base| {
            // Any number of bits is equally likely, so many are small and many are near the limits.
            const wide = random.int(i64) >> random.int(u6);
            const edges = [_]i64{ 0, 1 << 53, -(1 << 53), 1 << 62, std.math.maxInt(i64), std.math.minInt(i64) };
            base.* = if (random.boolean()) edges[random.uintLessThan(usize, edges.len)] else wide;
        }
        return self;
    }

    /// Text is in UTF-8. It is always valid if `valid_text` is set.
    fn value(self: Generator, valid_text: bool) !Value {
        return switch (self.random.uintLessThan(u8, 12)) {
            0 => .null,
            1...3 => .{ .integer = self.integer() },
            4...6 => .{ .real = self.real() },
            7...10 => .{ .text = try self.bytes(valid_text) },
            else => .{ .blob = try self.bytes(false) },
        };
    }

    fn integer(self: Generator) i64 {
        return self.bases[self.random.uintLessThan(usize, self.bases.len)] +| self.random.intRangeAtMost(i64, -2, 2);
    }

    /// Never NaN, because sqlite3 has no such value.
    fn real(self: Generator) f64 {
        const near: f64 = @floatFromInt(self.integer());
        return switch (self.random.uintLessThan(u8, 8)) {
            0...3 => near,
            4 => near + 0.5,
            5 => std.math.nextAfter(f64, near, if (self.random.boolean()) std.math.inf(f64) else -std.math.inf(f64)),
            6 => ([_]f64{ -0.0, 5e-324, std.math.floatMax(f64), std.math.inf(f64), -std.math.inf(f64) })[self.random.uintLessThan(usize, 5)],
            else => {
                const any: f64 = @bitCast(self.random.int(u64));
                return if (std.math.isNan(any)) 0.0 else any;
            },
        };
    }

    fn bytes(self: Generator, valid_text: bool) ![]const u8 {
        // The characters from U+0102 on are in another order in each of the encodings.
        const valid = [_][]const u8{ "a", "a", "A", "A", "b", "B", " ", " ", " ", "\t", "\x00", "a\x00", "A\x00", "@", "[", "_", "z", "Z", "{", "é", "É", "\u{102}", "\u{201}", "\u{ffee}", "\u{1f600}" };
        const invalid = [_][]const u8{ "\x80", "\xc3", "\xff" };
        const pieces: []const []const u8 = if (valid_text) &valid else &(valid ++ invalid);
        var out: std.ArrayList(u8) = .empty;
        for (0..self.random.uintAtMost(usize, 4)) |_| try out.appendSlice(self.arena, pieces[self.random.uintLessThan(usize, pieces.len)]);
        return out.items;
    }
};

/// Writes SQL for exactly `value`. Text is in the encoding of the database.
pub fn writeValue(out: *Io.Writer, value: Value) !void {
    switch (value) {
        .null => try out.writeAll("NULL"),
        // The smallest integer cannot be written as `-9223372036854775808` in every place.
        .integer => |integer| if (integer == std.math.minInt(i64)) try out.writeAll("(-9223372036854775807 - 1)") else try out.print("{d}", .{integer}),
        .real => |real| try out.print("ieee754_from_blob(x'{X:0>16}')", .{@as(u64, @bitCast(real))}),
        .text => |bytes| try out.print("CAST(x'{X}' AS TEXT)", .{bytes}),
        .blob => |bytes| try out.print("x'{X}'", .{bytes}),
    }
}

/// Which results the seeds led to, so that the comparison cannot pass without trying the hard ones.
const Seen = struct {
    /// By the types of the two values, and the order.
    orders: std.StaticBitSet(5 * 5 * 3) = .empty,
    /// Collations that gave another order than `binary`.
    collations: std.EnumSet(Collation) = .empty,

    fn add(self: *Seen, a: Value, b: Value, collation: Collation, order: Order) void {
        self.orders.set(index(a, b, order));
        if (order != azito.compare.order(a, b, .binary)) self.collations.insert(collation);
    }

    fn index(a: std.meta.Tag(Value), b: std.meta.Tag(Value), order: Order) usize {
        const place: usize = switch (order) {
            .lt => 0,
            .eq => 1,
            .gt => 2,
        };
        return (@as(usize, @backingInt(a)) * 5 + @backingInt(b)) * 3 + place;
    }

    fn expectAll(self: Seen) !void {
        const numbers = [_]std.meta.Tag(Value){ .integer, .real };
        for ([_]Order{ .lt, .eq, .gt }) |order| {
            for (numbers) |a| {
                for (numbers) |b| try testing.expect(self.orders.isSet(index(a, b, order)));
            }
            try testing.expect(self.orders.isSet(index(.text, .text, order)));
            try testing.expect(self.orders.isSet(index(.blob, .blob, order)));
        }
        try testing.expect(self.orders.isSet(index(.null, .null, .eq)));
        for ([_]std.meta.Tag(Value){ .null, .integer, .real }) |tag| {
            for ([_]std.meta.Tag(Value){ .text, .blob }) |later| {
                try testing.expect(self.orders.isSet(index(tag, later, .lt)));
                try testing.expect(self.orders.isSet(index(later, tag, .gt)));
            }
        }
        try testing.expect(self.orders.isSet(index(.text, .blob, .lt)));
        try testing.expect(self.collations.contains(.nocase));
        try testing.expect(self.collations.contains(.rtrim));
    }
};

test "compare: seeded pairs and sorting have the answers of sqlite3" {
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
    const generator: Generator = .init(arena, prng.random());
    const encoding = encodings[@intCast(seed % encodings.len)];
    // The same values, with text in UTF-8 and in the encoding of the database.
    var in_utf8: [value_count]Value = undefined;
    var stored: [value_count]Value = undefined;
    var setup: Io.Writer.Allocating = .init(arena);
    // The column has no type, so the values are stored and compared as they are.
    try setup.writer.print("PRAGMA encoding = '{s}'; CREATE TABLE t(id INTEGER PRIMARY KEY, v)", .{encoding.pragma});
    for (&in_utf8, &stored, 0..) |*plain, *encoded, i| {
        plain.* = try generator.value(encoding.utf16 != null);
        encoded.* = plain.*;
        if (encoding.utf16) |endian| {
            if (plain.* == .text) encoded.* = .{ .text = try azito.text.utf8ToUtf16(arena, plain.text, endian) };
        }
        try setup.writer.print(";\nINSERT INTO t VALUES ({d}, ", .{i});
        try writeValue(&setup.writer, encoded.*);
        try setup.writer.writeByte(')');
    }

    var list: std.ArrayList(statements.Statement) = .empty;
    try list.append(arena, .{ .sql = setup.written(), .columns = 0 });
    for (std.enums.values(Collation)) |collation| {
        const name = @tagName(collation);
        try list.append(arena, .{ .sql = try std.fmt.allocPrint(
            arena,
            "SELECT a.v < b.v COLLATE {0s}, a.v = b.v COLLATE {0s}, a.v > b.v COLLATE {0s}, a.v IS b.v COLLATE {0s} FROM t a, t b ORDER BY a.id, b.id",
            .{name},
        ), .columns = 4 });
        try list.append(arena, .{ .sql = try std.fmt.allocPrint(arena, "SELECT id FROM t ORDER BY v COLLATE {s}, id", .{name}), .columns = 1 });
    }
    const answers = try statements.run(arena, space, sqlite3, ":memory:", list.items, &log.writer);
    for (answers) |answer| {
        errdefer std.debug.print("refusal: {?s}\n", .{answer.refusal});
        try testing.expectEqual(null, answer.refusal);
    }

    for (std.enums.values(Collation), 0..) |collation, n| {
        errdefer std.debug.print("{t} in {s}\n", .{ collation, encoding.pragma });
        const values = if (collation == .binary) &stored else &in_utf8;
        const pairs = answers[1 + n * 2].rows;
        try testing.expectEqual(value_count * value_count, pairs.len);
        for (values, 0..) |a, i| {
            for (values, 0..) |b, j| {
                errdefer std.debug.print("{any} and {any}\n", .{ a, b });
                var actual: [4]statements.Value = undefined;
                for (&actual, std.enums.values(Operator)) |*one, operator| one.* = operator.answer(a, b, collation);
                try testing.expectEqualDeep(pairs[i * value_count + j], &actual);

                const order = azito.compare.order(a, b, collation);
                try testing.expectEqual(order.invert(), azito.compare.order(b, a, collation));
                seen.add(a, b, collation, order);
            }
        }

        var ids: [value_count]usize = undefined;
        for (&ids, 0..) |*id, i| id.* = i;
        // This sort keeps the order of equal values, which is the order of their ids.
        std.mem.sort(usize, &ids, SortContext{ .values = values, .collation = collation }, SortContext.lessThan);
        const sorted = answers[2 + n * 2].rows;
        try testing.expectEqual(value_count, sorted.len);
        for (sorted, ids) |row, id| try testing.expectEqual(@as(i64, @intCast(id)), row[0].integer);
    }
}

const SortContext = struct {
    values: []const Value,
    collation: Collation,

    fn lessThan(self: SortContext, a: usize, b: usize) bool {
        return azito.compare.order(self.values[a], self.values[b], self.collation) == .lt;
    }
};

/// Changes the name of a built-in collation a little, or not at all. The sqlite3 shell adds collations of its own, but none has a similar name.
fn collationName(arena: Allocator, random: std.Random) ![]const u8 {
    var name: std.ArrayList(u8) = .empty;
    try name.appendSlice(arena, @tagName(random.enumValue(Collation)));
    for (name.items) |*byte| {
        if (random.boolean()) byte.* = std.ascii.toUpper(byte.*);
    }
    const place = random.uintLessThan(usize, name.items.len);
    switch (random.uintLessThan(u8, 8)) {
        0 => _ = name.orderedRemove(place),
        1 => name.items[place] = random.intRangeAtMost(u8, ' ', '~'),
        2 => try name.insertSlice(arena, place, ([_][]const u8{ " ", "\"", "'", "é", "_" })[random.uintLessThan(usize, 5)]),
        3 => try name.append(arena, ' '),
        4 => name.shrinkRetainingCapacity(place),
        else => {},
    }
    return name.items;
}

test "compare: seeded collation names are accepted or refused as by sqlite3" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}", .{log.written()});

            const names = try arena.alloc([]const u8, seeds.count * 4);
            const list = try arena.alloc(statements.Statement, names.len);
            for (names, list, 0..) |*name, *statement, seed| {
                var prng: std.Random.DefaultPrng = .init(seed);
                name.* = try collationName(arena, prng.random());
                const quoted = try std.mem.replaceOwned(u8, arena, name.*, "\"", "\"\"");
                statement.* = .{ .sql = try std.fmt.allocPrint(arena, "SELECT 'a ' = 'A' COLLATE \"{s}\", 'a ' = 'a' COLLATE \"{s}\"", .{ quoted, quoted }), .columns = 2 };
            }
            const answers = try statements.run(arena, space, sqlite3, ":memory:", list, &log.writer);
            var accepted: usize = 0;
            for (names, answers, 0..) |name, answer, seed| {
                errdefer std.debug.print("seed {d}, collation \"{s}\"\nrefusal: {?s}\n", .{ seed, name, answer.refusal });
                const collation = Collation.parse(name) catch |err| {
                    try testing.expectEqual(error.UnknownCollation, err);
                    try testing.expectEqual(0, answer.rows.len);
                    try expectRefusal(try refusalOf(arena, name), answer.refusal);
                    continue;
                };
                try testing.expectEqual(null, answer.refusal);
                accepted += 1;
                const actual = [_]statements.Value{
                    Operator.equal.answer(.{ .text = "a " }, .{ .text = "A" }, collation),
                    Operator.equal.answer(.{ .text = "a " }, .{ .text = "a" }, collation),
                };
                try testing.expectEqualDeep(@as([]const []const statements.Value, &.{&actual}), answer.rows);
            }
            try testing.expect(accepted > 0 and accepted < names.len);
        }
    }.run);
}
