//! Tests that compare the functions of `azito.functions` with the answers of the real sqlite3.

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
const functions = azito.functions;
const Value = azito.record.Value;

const Call = struct {
    name: []const u8,
    arguments: []const Value,

    /// Compares what azito does for this call with what sqlite3 did. Returns null if both refuse it.
    fn check(self: Call, arena: Allocator, is_old: bool, answer: statements.Answer) !?Value {
        errdefer std.debug.print("{s} of {any}\nrefusal: {?s}\n", .{ self.name, self.arguments, answer.refusal });
        const function = functions.find(self.name, self.arguments.len) catch |err| {
            try testing.expectEqual(0, answer.rows.len);
            const expected = switch (err) {
                error.UnknownFunction => try std.fmt.allocPrint(arena, "no such function: {s}", .{self.name}),
                error.WrongArgumentCount => try std.fmt.allocPrint(arena, "wrong number of arguments to function {s}()", .{self.name}),
            };
            try expectRefusal(expected, answer);
            return null;
        };
        const actual = function.call(arena, self.arguments, .binary) catch |err| switch (err) {
            error.IntegerOverflow => {
                try testing.expectEqual(0, answer.rows.len);
                try expectRefusal("integer overflow", answer);
                return null;
            },
            // No call here has a result near the limit on lengths.
            error.OutOfMemory, error.TooBig => return err,
        };
        try testing.expectEqual(null, answer.refusal);
        if (!(is_old and self.dependsOnVersion(actual))) {
            try testing.expectEqualDeep(@as([]const []const statements.Value, &.{&.{answerOf(actual)}}), answer.rows);
        }
        return actual;
    }

    /// The first line of the message has the line number before the reason. The lines after it quote the SQL.
    fn expectRefusal(reason: []const u8, answer: statements.Answer) !void {
        const message = answer.refusal orelse return error.TestExpectedRefusal;
        const first_line = message[0 .. std.mem.findScalar(u8, message, '\n') orelse message.len];
        if (!std.mem.endsWith(u8, first_line, reason)) return error.TestUnexpectedRefusal;
    }

    /// Whether versions before 3.55, which azito follows, can give another answer than `actual`, the answer of azito.
    fn dependsOnVersion(self: Call, actual: Value) bool {
        // Only `abs` and `round` give real numbers. For a result of 0, the old versions can keep the sign.
        // They do not read the word `inf` as a number.
        if (actual == .real and (actual.real == 0 or std.math.isInf(actual.real))) return true;
        const is_round = std.ascii.eqlIgnoreCase(self.name, "round");
        const is_substr = std.ascii.eqlIgnoreCase(self.name, "substr");
        const is_length = std.ascii.eqlIgnoreCase(self.name, "length");
        for (self.arguments, 0..) |argument, i| switch (argument) {
            .null => {},
            // They write some real numbers with other digits.
            .real => return true,
            // For `substr`, they round numbers past the limit on lengths in another way.
            // For `round`, they use only the low 32 bits of the number of places.
            .integer => |integer| if ((is_substr or is_round) and i > 0 and @abs(integer) >= functions.max_length) return true,
            .text, .blob => |bytes| {
                // They read and round many digits in another way.
                if (actual == .real and bytes.len > 9) return true;
                if (is_substr and i > 0 and bytes.len > 9) return true;
                // A part of an empty blob is NULL in them.
                if (is_substr and i == 0 and argument == .blob and bytes.len == 0) return true;
                // They count every continuation byte that belongs to no character as one.
                if ((is_substr or is_length) and i == 0 and argument == .text and hasStrayPair(bytes)) return true;
            },
        };
        return false;
    }
};

/// Whether two continuation bytes follow each other without a byte from 0xC0 on before them.
fn hasStrayPair(text: []const u8) bool {
    var strays: ?usize = 0;
    for (text) |byte| switch (byte) {
        0x00...0x7f => strays = 0,
        0x80...0xbf => if (strays) |count| {
            if (count == 1) return true;
            strays = count + 1;
        },
        0xc0...0xff => strays = null,
    };
    return false;
}

const version_query: statements.Statement = .{ .sql = "SELECT sqlite_version()", .columns = 1 };

fn isOld(answer: statements.Answer) !bool {
    return !try oracle.atLeastVersion(answer.rows[0][0].text, 3, 55);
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

/// A call written out in SQL, and the same one for azito.
const Case = struct {
    sql: []const u8,
    call: Call,
    /// null if the call is refused.
    expected: ?Value,
};

fn case(sql: []const u8, name: []const u8, arguments: []const Value, expected: ?Value) Case {
    return .{ .sql = sql, .call = .{ .name = name, .arguments = arguments }, .expected = expected };
}

const cases = [_]Case{
    case("length('a'||char(0)||'b')", "length", &.{.{ .text = "a\x00b" }}, .{ .integer = 1 }),
    case("length(12.50)", "length", &.{.{ .real = 12.50 }}, .{ .integer = 4 }),
    case("length(CAST(x'F0908080' AS TEXT))", "length", &.{.{ .text = "\xf0\x90\x80\x80" }}, .{ .integer = 1 }),
    case("substr('hello', 0, 2)", "substr", &.{ .{ .text = "hello" }, .{ .integer = 0 }, .{ .integer = 2 } }, .{ .text = "h" }),
    case("substr('hello', -2, -2)", "substr", &.{ .{ .text = "hello" }, .{ .integer = -2 }, .{ .integer = -2 } }, .{ .text = "el" }),
    case("substr('hello', 2, -5)", "substr", &.{ .{ .text = "hello" }, .{ .integer = 2 }, .{ .integer = -5 } }, .{ .text = "h" }),
    case("substr(12345, 2, 2)", "substr", &.{ .{ .integer = 12345 }, .{ .integer = 2 }, .{ .integer = 2 } }, .{ .text = "23" }),
    // NULL before 3.55.
    case("substr(x'', 1)", "substr", &.{ .{ .blob = "" }, .{ .integer = 1 } }, .{ .blob = "" }),
    // The length counts these bytes in another way than the place does.
    case("substr(CAST(x'808061' AS TEXT), 1, 1)", "substr", &.{ .{ .text = "\x80\x80a" }, .{ .integer = 1 }, .{ .integer = 1 } }, .{ .text = "\x80\x80" }),
    case("substr(CAST(x'808061' AS TEXT), -1)", "substr", &.{ .{ .text = "\x80\x80a" }, .{ .integer = -1 } }, .{ .text = "" }),
    case("upper('aé')", "upper", &.{.{ .text = "aé" }}, .{ .text = "Aé" }),
    // Only spaces are removed.
    case("trim(char(9)||'a')", "trim", &.{.{ .text = "\ta" }}, .{ .text = "\ta" }),
    case("replace('abc', '', 'x')", "replace", &.{ .{ .text = "abc" }, .{ .text = "" }, .{ .text = "x" } }, .{ .text = "abc" }),
    case("replace('abc', 'b', NULL)", "replace", &.{ .{ .text = "abc" }, .{ .text = "b" }, .null }, .null),
    case("replace('abc', '', NULL)", "replace", &.{ .{ .text = "abc" }, .{ .text = "" }, .null }, .{ .text = "abc" }),
    case("instr('hello', '')", "instr", &.{ .{ .text = "hello" }, .{ .text = "" } }, .{ .integer = 1 }),
    case("instr('abc', x'62')", "instr", &.{ .{ .text = "abc" }, .{ .blob = "b" } }, .{ .integer = 2 }),
    case("instr(x'C3A962', x'62')", "instr", &.{ .{ .blob = "éb" }, .{ .blob = "b" } }, .{ .integer = 3 }),
    case("instr(x'C3A962', 'b')", "instr", &.{ .{ .blob = "éb" }, .{ .text = "b" } }, .{ .integer = 2 }),
    case("hex(255)", "hex", &.{.{ .integer = 255 }}, .{ .text = "323535" }),
    case("hex(NULL)", "hex", &.{.null}, .{ .text = "" }),
    case("hex('a'||char(0)||'b')", "hex", &.{.{ .text = "a\x00b" }}, .{ .text = "610062" }),
    case("quote(NULL)", "quote", &.{.null}, .{ .text = "NULL" }),
    case("quote(1e999)", "quote", &.{.{ .real = std.math.inf(f64) }}, .{ .text = "9.0e+999" }),
    case("quote(-1e999)", "quote", &.{.{ .real = -std.math.inf(f64) }}, .{ .text = "-9.0e+999" }),
    case("quote('a'||char(0)||'b')", "quote", &.{.{ .text = "a\x00b" }}, .{ .text = "'a'" }),
    case("quote('it''s')", "quote", &.{.{ .text = "it's" }}, .{ .text = "'it''s'" }),
    case("quote(x'00ff')", "quote", &.{.{ .blob = "\x00\xff" }}, .{ .text = "X'00FF'" }),
    case("abs('-2')", "abs", &.{.{ .text = "-2" }}, .{ .real = 2 }),
    case("abs('abc')", "abs", &.{.{ .text = "abc" }}, .{ .real = 0 }),
    // 0.0 before 3.55.
    case("abs('-Inf')", "abs", &.{.{ .text = "-Inf" }}, .{ .real = std.math.inf(f64) }),
    case("abs(-9223372036854775808)", "abs", &.{.{ .integer = std.math.minInt(i64) }}, null),
    case("abs(-9223372036854775807)", "abs", &.{.{ .integer = -std.math.maxInt(i64) }}, .{ .integer = std.math.maxInt(i64) }),
    case("round(2.5)", "round", &.{.{ .real = 2.5 }}, .{ .real = 3 }),
    case("round(-2.5)", "round", &.{.{ .real = -2.5 }}, .{ .real = -3 }),
    case("round(1.005, 2)", "round", &.{ .{ .real = 1.005 }, .{ .integer = 2 } }, .{ .real = 1 }),
    case("round(2.675, 2)", "round", &.{ .{ .real = 2.675 }, .{ .integer = 2 } }, .{ .real = 2.67 }),
    case("round(1.5, -1)", "round", &.{ .{ .real = 1.5 }, .{ .integer = -1 } }, .{ .real = 2 }),
    case("round(1, NULL)", "round", &.{ .{ .integer = 1 }, .null }, .null),
    // 1.0 before 3.55.
    case("round(0.49999999999999994)", "round", &.{.{ .real = 0.49999999999999994 }}, .{ .real = 0 }),
    case("typeof(round(5))", "typeof", &.{.{ .real = 5 }}, .{ .text = "real" }),
    case("round(5)", "round", &.{.{ .integer = 5 }}, .{ .real = 5 }),
    case("typeof(NULL)", "typeof", &.{.null}, .{ .text = "null" }),
    case("abs()", "abs", &.{}, null),
    case("round(1, 2, 3)", "round", &.{ .{ .integer = 1 }, .{ .integer = 2 }, .{ .integer = 3 } }, null),
    case("length()", "length", &.{}, null),
    case("length(1, 2)", "length", &.{ .{ .integer = 1 }, .{ .integer = 2 } }, null),
    // The message has the name as it was written.
    case("LENGTH()", "LENGTH", &.{}, null),
    case("nope(1)", "nope", &.{.{ .integer = 1 }}, null),
    case("lengt(1)", "lengt", &.{.{ .integer = 1 }}, null),
    case("lenght(1)", "lenght", &.{.{ .integer = 1 }}, null),
    case("length_(1)", "length_", &.{.{ .integer = 1 }}, null),
    case("coalesce(NULL, 2, 3)", "coalesce", &.{ .null, .{ .integer = 2 }, .{ .integer = 3 } }, .{ .integer = 2 }),
    case("coalesce(NULL, NULL)", "coalesce", &.{ .null, .null }, .null),
    case("coalesce()", "coalesce", &.{}, null),
    case("coalesce(1)", "coalesce", &.{.{ .integer = 1 }}, null),
    case("ifnull(1)", "ifnull", &.{.{ .integer = 1 }}, null),
    case("ifnull(1, 2, 3)", "ifnull", &.{ .{ .integer = 1 }, .{ .integer = 2 }, .{ .integer = 3 } }, null),
    case("nullif(1, 1.0)", "nullif", &.{ .{ .integer = 1 }, .{ .real = 1 } }, .null),
    case("nullif(1, '1')", "nullif", &.{ .{ .integer = 1 }, .{ .text = "1" } }, .{ .integer = 1 }),
    case("nullif(1, NULL)", "nullif", &.{ .{ .integer = 1 }, .null }, .{ .integer = 1 }),
    case("nullif(1)", "nullif", &.{.{ .integer = 1 }}, null),
    case("max(1, NULL)", "max", &.{ .{ .integer = 1 }, .null }, .null),
    case("min(1, NULL)", "min", &.{ .{ .integer = 1 }, .null }, .null),
    // Of equal arguments, `max` gives the first, and `min` the last.
    case("max(1, 1.0)", "max", &.{ .{ .integer = 1 }, .{ .real = 1 } }, .{ .integer = 1 }),
    case("max(1.0, 1)", "max", &.{ .{ .real = 1 }, .{ .integer = 1 } }, .{ .real = 1 }),
    case("min(1, 1.0)", "min", &.{ .{ .integer = 1 }, .{ .real = 1 } }, .{ .real = 1 }),
    case("min(1.0, 1)", "min", &.{ .{ .real = 1 }, .{ .integer = 1 } }, .{ .integer = 1 }),
    case("max(9, '1', x'')", "max", &.{ .{ .integer = 9 }, .{ .text = "1" }, .{ .blob = "" } }, .{ .blob = "" }),
    case("max()", "max", &.{}, null),
    case("MIN()", "MIN", &.{}, null),
};

test "functions: well-known differences have the answers of sqlite3" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}", .{log.written()});

            var list: [1 + cases.len]statements.Statement = undefined;
            list[0] = version_query;
            for (list[1..], cases) |*statement, one| {
                statement.* = .{ .sql = try std.mem.concat(arena, u8, &.{ "SELECT ", one.sql }), .columns = 1 };
            }
            const answers = try statements.run(arena, space, sqlite3, ":memory:", &list, &log.writer);
            const is_old = try isOld(answers[0]);
            for (cases, answers[1..]) |one, answer| {
                errdefer std.debug.print("{s}\n", .{one.sql});
                try testing.expectEqualDeep(one.expected, try one.call.check(arena, is_old, answer));
            }
        }
    }.run);
}

/// How many calls each seed makes.
const call_count = 60;

/// Makes calls whose arguments often have something to do with each other.
const Generator = struct {
    arena: Allocator,
    random: std.Random,

    fn call(self: Generator) !Call {
        const function = functions.table[self.random.uintLessThan(usize, functions.table.len)];
        var count = if (self.random.uintLessThan(u8, 12) == 0)
            self.random.uintAtMost(usize, 4)
        else
            self.random.intRangeAtMost(usize, function.min_arguments, @min(function.max_arguments, 5));
        // This would be an aggregate function, which sqlite3 answers.
        if (azito.resolve.isAggregate(function.name, count)) count = 0;
        const arguments = try self.arena.alloc(Value, count);
        const is_substr = std.mem.eql(u8, function.name, "substr");
        for (arguments, 0..) |*argument, i| {
            argument.* = if (function.run == .first_not_null and self.random.boolean())
                .null
            else if (i > 0 and is_substr and self.random.uintLessThan(u8, 8) > 0)
                try self.place()
            else if (i > 0 and self.random.uintLessThan(u8, 3) > 0)
                try self.partOf(arguments[0])
            else
                try self.value();
        }
        return .{ .name = try self.nameLike(function.name), .arguments = arguments };
    }

    /// Pieces that no function of sqlite3 has in its name.
    const foreign = [_][]const u8{ " ", "\"", "'", "é", "!", "." };

    /// Changes the case of some letters, and sometimes puts one of `foreign` into the name. A changed letter could
    /// make a name that only sqlite3 knows, such as `power` from `lower`, and which ones it knows depends on its build.
    fn nameLike(self: Generator, name: []const u8) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(self.arena, name);
        for (out.items) |*byte| {
            if (self.random.uintLessThan(u8, 4) == 0) byte.* = std.ascii.toUpper(byte.*);
        }
        const index = self.random.uintLessThan(usize, name.len);
        switch (self.random.uintLessThan(u8, 40)) {
            0, 1 => try out.replaceRange(self.arena, index, 1, self.pick(&foreign)),
            2 => try out.insertSlice(self.arena, index, self.pick(&foreign)),
            3 => try out.appendSlice(self.arena, self.pick(&foreign)),
            else => {},
        }
        return out.items;
    }

    fn value(self: Generator) !Value {
        return switch (self.random.uintLessThan(u8, 20)) {
            0 => .null,
            1, 2 => .{ .integer = self.random.int(i64) >> self.random.int(u6) },
            3, 4 => .{ .real = self.real() },
            5...15 => .{ .text = try self.bytes() },
            else => .{ .blob = try self.bytes() },
        };
    }

    /// Never NaN, because sqlite3 has no such value.
    fn real(self: Generator) f64 {
        const any: f64 = @bitCast(self.random.int(u64));
        if (std.math.isNan(any) or self.random.boolean()) return @as(f64, @floatFromInt(self.random.intRangeAtMost(i16, -999, 999))) / 4;
        return any;
    }

    /// Text with characters of every length, NULs, and bytes that are not UTF-8.
    fn bytes(self: Generator) ![]const u8 {
        const pieces = [_][]const u8{ "a", "a", "a", "A", "b", "Z", "z", "{", "1", "2", ".", " ", " ", " ", "\t", "\x00", "é", "é", "è", "É", "\u{800}", "\u{1f600}", "\x80", "\xa9", "\xc3", "\xf0\x90\x80\x80", "\xff" };
        var out: std.ArrayList(u8) = .empty;
        for (0..self.random.uintAtMost(usize, 8)) |_| try out.appendSlice(self.arena, self.pick(&pieces));
        return out.items;
    }

    /// A few bytes of `whole`, which can start or end inside a character.
    fn partOf(self: Generator, whole: Value) !Value {
        const all = switch (whole) {
            .null => "",
            .integer, .real => try azito.convert.numberText(self.arena, whole),
            .text, .blob => |given| given,
        };
        const start = self.random.uintAtMost(usize, all.len);
        const part = all[start..][0..self.random.uintAtMost(usize, @min(3, all.len - start))];
        return if (self.random.uintLessThan(u8, 3) == 0) .{ .blob = part } else .{ .text = part };
    }

    /// A start or a count for `substr`.
    fn place(self: Generator) !Value {
        const edges = [_]i64{ 0, 1 << 31, -(1 << 31), 1 << 32, functions.max_length, -functions.max_length, std.math.maxInt(i64), std.math.minInt(i64) };
        const near = self.random.intRangeAtMost(i64, -10, 10);
        return switch (self.random.uintLessThan(u8, 12)) {
            0 => .{ .integer = edges[self.random.uintLessThan(usize, edges.len)] +| near },
            1 => .{ .real = @as(f64, @floatFromInt(near)) / 2 },
            2 => .{ .text = try std.fmt.allocPrint(self.arena, "{s}{d}{s}", .{ self.pick(&.{ "", " ", "x" }), near, self.pick(&.{ "", ".9", "e1", "x" }) }) },
            else => .{ .integer = near },
        };
    }

    fn pick(self: Generator, pieces: []const []const u8) []const u8 {
        return pieces[self.random.uintLessThan(usize, pieces.len)];
    }
};

/// What the seeds led to, so that the comparison cannot pass without trying the hard calls.
const Seen = struct {
    unknown: bool = false,
    /// By the place in `functions.table`.
    wrong_count: std.StaticBitSet(functions.table.len) = .empty,
    null_result: std.StaticBitSet(functions.table.len) = .empty,
    /// Results that take some work: a number over 1, or a text or blob that is not empty and differs from the text or blob in the first argument.
    worked: std.StaticBitSet(functions.table.len) = .empty,
    instr_none: bool = false,
    substr_blob: bool = false,

    fn add(self: *Seen, call: Call, result: ?Value) void {
        const index = for (functions.table, 0..) |function, i| {
            if (std.ascii.eqlIgnoreCase(call.name, function.name)) break i;
        } else {
            self.unknown = true;
            return;
        };
        switch (result orelse {
            _ = functions.find(call.name, call.arguments.len) catch self.wrong_count.set(index);
            return;
        }) {
            .null => self.null_result.set(index),
            .integer => |integer| {
                if (integer > 1) self.worked.set(index);
                if (integer == 0 and std.mem.eql(u8, functions.table[index].name, "instr")) self.instr_none = true;
            },
            .real => |real| if (real > 1) self.worked.set(index),
            .text, .blob => |bytes| {
                switch (call.arguments[0]) {
                    .null, .integer, .real => return,
                    .text, .blob => |before| if (bytes.len == 0 or std.mem.eql(u8, before, bytes)) return,
                }
                self.worked.set(index);
                if (result.? == .blob) self.substr_blob = true;
            },
        }
    }

    fn expectAll(self: Seen) !void {
        errdefer std.debug.print("{any}\n", .{self});
        try testing.expect(self.unknown and self.instr_none and self.substr_blob);
        for ([_]std.StaticBitSet(functions.table.len){ self.wrong_count, self.worked }) |set| {
            try testing.expectEqual(functions.table.len, set.count());
        }
        for (functions.table, 0..) |function, i| {
            // These answer NULL with a text.
            const never_null = for (Described.names) |name| {
                if (std.mem.eql(u8, function.name, name)) break true;
            } else false;
            try testing.expectEqual(!never_null, self.null_result.isSet(i));
        }
    }
};

test "functions: a seeded name is in the table or has a piece that no function has" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var prng: std.Random.DefaultPrng = .init(0);
    const generator: Generator = .{ .arena = arena_state.allocator(), .random = prng.random() };
    var known: usize = 0;
    var changed: usize = 0;
    for (0..2_000) |_| {
        for (functions.table) |function| {
            const name = try generator.nameLike(function.name);
            errdefer std.debug.print("{s} from {s}\n", .{ name, function.name });
            if (std.ascii.eqlIgnoreCase(name, function.name)) {
                known += 1;
                continue;
            }
            changed += 1;
            // Letters, digits and `_` make up every name except those of the operators `->` and `->>`.
            for (name) |byte| {
                if (!std.ascii.isAlphanumeric(byte) and std.mem.findScalar(u8, "_->", byte) == null) break;
            } else return error.TestNameCouldExist;
        }
    }
    try testing.expect(known > 0 and changed > 0);
}

test "functions: seeded calls are answered or refused as by sqlite3" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var seen: Seen = .{};
            for (0..seeds.count) |seed| {
                errdefer std.debug.print("seed {d}\n", .{seed});
                try checkCalls(Generator, space, sqlite3, seed, &seen);
            }
            try seen.expectAll();
        }
    }.run);
}

/// `seen` is a pointer to what collects the calls and their results.
fn checkCalls(comptime Calls: type, space: Workspace, sqlite3: oracle.Sqlite3, seed: u64, seen: anytype) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var log: Io.Writer.Allocating = .init(arena);
    errdefer std.debug.print("{s}", .{log.written()});

    var prng: std.Random.DefaultPrng = .init(seed);
    const generator: Calls = .{ .arena = arena, .random = prng.random() };
    var calls: [call_count]Call = undefined;
    var list: [1 + call_count]statements.Statement = undefined;
    list[0] = version_query;
    for (&calls, list[1..]) |*call, *statement| {
        call.* = try generator.call();
        var sql: Io.Writer.Allocating = .init(arena);
        try sql.writer.print("SELECT \"{s}\"(", .{try std.mem.replaceOwned(u8, arena, call.name, "\"", "\"\"")});
        for (call.arguments, 0..) |argument, i| {
            if (i > 0) try sql.writer.writeAll(", ");
            try writeValue(&sql.writer, argument);
        }
        try sql.writer.writeByte(')');
        statement.* = .{ .sql = sql.written(), .columns = 1 };
    }
    const answers = try statements.run(arena, space, sqlite3, ":memory:", &list, &log.writer);
    const is_old = try isOld(answers[0]);
    for (calls, answers[1..]) |call, answer| seen.add(call, try call.check(arena, is_old, answer));
}

/// Makes calls of the functions of numbers and types, with numbers near the places where the answers change.
const NumberGenerator = struct {
    arena: Allocator,
    random: std.Random,

    fn call(self: NumberGenerator) !Call {
        const names = [_][]const u8{ "round", "round", "round", "abs", "quote", "hex", "typeof" };
        const name = names[self.random.uintLessThan(usize, names.len)];
        if (std.mem.eql(u8, name, "round") and self.random.uintLessThan(u8, 4) > 0) {
            // Often the last digit is the one to round.
            const digit_count = self.random.uintAtMost(u8, 20);
            const near = @as(i64, digit_count) - self.random.intRangeAtMost(i64, -1, 2);
            return self.callOf(name, &.{ try self.value(digit_count), try self.places(near) });
        }
        return self.callOf(name, &.{try self.value(self.random.uintAtMost(u8, 20))});
    }

    fn callOf(self: NumberGenerator, name: []const u8, arguments: []const Value) !Call {
        return .{ .name = name, .arguments = try self.arena.dupe(Value, arguments) };
    }

    /// `digit_count` is how many digits a decimal number has after the point.
    fn value(self: NumberGenerator, digit_count: u8) !Value {
        return switch (self.random.uintLessThan(u8, 20)) {
            0 => .null,
            1...4 => .{ .integer = self.integer() },
            5...13 => .{ .real = self.real(digit_count) },
            14...16 => .{ .text = try self.text(digit_count) },
            17 => .{ .blob = try self.text(digit_count) },
            // Quotes, and a NUL that hides some of them.
            18 => .{ .text = try self.quotes() },
            else => .{ .blob = try self.quotes() },
        };
    }

    fn integer(self: NumberGenerator) i64 {
        const edges = [_]i64{ 0, 1 << 52, -(1 << 52), std.math.maxInt(i64), std.math.minInt(i64) };
        if (self.random.uintLessThan(u8, 3) > 0) return self.random.int(i64) >> self.random.int(u6);
        return edges[self.random.uintLessThan(usize, edges.len)] +| self.random.intRangeAtMost(i64, -1, 1);
    }

    /// Never NaN, because sqlite3 has no such value.
    fn real(self: NumberGenerator, digit_count: u8) f64 {
        const whole: f64 = @floatFromInt(self.random.int(i64) >> self.random.int(u6));
        const edges = [_]f64{ -0.0, 0.49999999999999994, 0x1p52, -0x1p52, 0x1p52 - 0.5, 5e-324, std.math.floatMax(f64), std.math.inf(f64), -std.math.inf(f64) };
        return switch (self.random.uintLessThan(u8, 8)) {
            0 => edges[self.random.uintLessThan(usize, edges.len)],
            1 => whole + 0.5,
            2 => std.math.nextAfter(f64, whole + 0.5, if (self.random.boolean()) std.math.inf(f64) else -std.math.inf(f64)),
            // Any bits, but with digits on both sides of the point.
            3 => std.math.ldexp(1 + self.random.float(f64), self.random.intRangeAtMost(i32, -100, 55)),
            // A decimal number that ends in 5.
            4, 5 => (@as(f64, @floatFromInt(self.random.int(i32) >> self.random.int(u5))) * 10 + 5) / std.math.pow(f64, 10, @floatFromInt(digit_count)),
            else => whole / std.math.pow(f64, 10, @floatFromInt(digit_count)),
        };
    }

    /// A number, sometimes with something around it.
    fn text(self: NumberGenerator, digit_count: u8) ![]const u8 {
        const words = [_][]const u8{ "Inf", "inf", "INF", "Infinity", "NaN" };
        const number: Value = if (self.random.uintLessThan(u8, 8) == 0)
            .{ .text = words[self.random.uintLessThan(usize, words.len)] }
        else if (self.random.uintLessThan(u8, 3) == 0) .{ .integer = self.integer() } else .{ .real = self.real(digit_count) };
        const before = [_][]const u8{ "", "", "", " ", "\n", "+", "-", "x" };
        const after = [_][]const u8{ "", "", "", " ", "x", "e1", "5", "\x005" };
        return std.mem.concat(self.arena, u8, &.{
            before[self.random.uintLessThan(usize, before.len)],
            if (number == .text) number.text else try azito.convert.numberText(self.arena, number),
            after[self.random.uintLessThan(usize, after.len)],
        });
    }

    fn quotes(self: NumberGenerator) ![]const u8 {
        const pieces = [_][]const u8{ "'", "'", "\"", "\\", "a", "\n", "é", "\x00", "\x80", "\xff" };
        var out: std.ArrayList(u8) = .empty;
        for (0..self.random.uintAtMost(usize, 6)) |_| try out.appendSlice(self.arena, pieces[self.random.uintLessThan(usize, pieces.len)]);
        return out.items;
    }

    /// A number of places for `round`.
    fn places(self: NumberGenerator, near: i64) !Value {
        const edges = [_]i64{ 0, 30, 1 << 31, 1 << 32, -(1 << 32), std.math.maxInt(i64), std.math.minInt(i64) };
        return switch (self.random.uintLessThan(u8, 12)) {
            0 => .null,
            1 => .{ .integer = edges[self.random.uintLessThan(usize, edges.len)] +| self.random.intRangeAtMost(i64, -1, 1) },
            2 => .{ .real = @as(f64, @floatFromInt(near)) + 0.75 },
            3 => .{ .text = try std.fmt.allocPrint(self.arena, " {d}.9x", .{near}) },
            4 => .{ .blob = try std.fmt.allocPrint(self.arena, "{d}e1", .{near}) },
            else => .{ .integer = near },
        };
    }
};

/// The functions that answer every value with a text.
const Described = struct {
    const names = [_][]const u8{ "hex", "quote", "typeof" };
    const tag_count = std.enums.values(std.meta.Tag(Value)).len;

    /// By the place in `names`, and the type of the argument.
    seen: std.StaticBitSet(names.len * tag_count) = .empty,

    fn add(self: *Described, call: Call) void {
        for (names, 0..) |name, i| {
            if (std.mem.eql(u8, call.name, name)) self.seen.set(i * tag_count + @backingInt(call.arguments[0]));
        }
    }
};

/// What the seeds of `NumberGenerator` led to, so that the comparison cannot pass without trying the hard calls.
const SeenNumbers = struct {
    const Kind = enum { overflow, abs_of_integer, abs_of_real, abs_of_text, no_places, up, down, kept, to_zero, few_places, many_places, null_places };

    kinds: std.EnumSet(Kind) = .empty,
    described: Described = .{},

    fn add(self: *SeenNumbers, call: Call, result: ?Value) void {
        self.described.add(call);
        const argument = call.arguments[0];
        const answer = result orelse return self.kinds.insert(.overflow);
        if (std.mem.eql(u8, call.name, "abs")) switch (argument) {
            .null => {},
            .integer => |integer| if (integer < 0) self.kinds.insert(.abs_of_integer),
            .real => |real| if (real < 0) self.kinds.insert(.abs_of_real),
            .text, .blob => if (answer.real > 0) self.kinds.insert(.abs_of_text),
        };
        if (!std.mem.eql(u8, call.name, "round")) return;
        if (call.arguments.len == 1) {
            self.kinds.insert(.no_places);
        } else switch (call.arguments[1]) {
            .null => self.kinds.insert(.null_places),
            .integer => |places| {
                if (places < 0) self.kinds.insert(.few_places);
                if (places > 30) self.kinds.insert(.many_places);
            },
            .real, .text, .blob => {},
        }
        if (argument != .real or answer != .real) return;
        const before = @abs(argument.real);
        const after = @abs(answer.real);
        self.kinds.insert(if (after > before) .up else if (after == before) .kept else if (after == 0) .to_zero else .down);
    }

    fn expectAll(self: SeenNumbers) !void {
        errdefer std.debug.print("{any}\n", .{self});
        try testing.expect(self.kinds.eql(.full));
        try testing.expectEqual(Described.names.len * Described.tag_count, self.described.seen.count());
    }
};

test "functions: seeded calls with numbers and quotes are answered or refused as by sqlite3" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var seen: SeenNumbers = .{};
            for (0..seeds.count) |seed| {
                errdefer std.debug.print("seed {d}\n", .{seed});
                try checkCalls(NumberGenerator, space, sqlite3, seed, &seen);
            }
            try seen.expectAll();
        }
    }.run);
}

test "functions: every function that sqlite3 is built with is there or known to be missing" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            // The names that are not words belong to operators. Some builds have `unknown`, which stands in for any function that
            // does not exist.
            const result = try sqlite3.run(space, ":memory:", &.{"SELECT DISTINCT name FROM pragma_function_list WHERE builtin AND name NOT LIKE '->%' AND name <> 'unknown';"}, .{});
            defer result.deinit(space.gpa);
            try testing.expectEqualStrings("", result.stderr);
            try testing.expect(result.term.success());
            var names = std.mem.tokenizeScalar(u8, result.stdout, '\n');
            var count: usize = 0;
            while (names.next()) |name| : (count += 1) {
                errdefer std.debug.print("{s}\n", .{name});
                const is_known = for (&functions.table) |*function| {
                    if (std.mem.eql(u8, name, function.name)) break true;
                } else azito.aggregate.Function.find(name) != null;
                try testing.expect(is_known != functions.isMissing(name));
            }
            try testing.expect(count > functions.table.len);
        }
    }.run);
}
