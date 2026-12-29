//! Tests that compare the answers of `azito.like` with those of sqlite3.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;
const azito = @import("azito");
const fake_sqlite3 = @import("fake.zig");
const oracle = @import("sqlite3.zig");
const seeds = @import("seeds.zig");
const statements = @import("statements.zig");
const Workspace = @import("workspace.zig").Workspace;
const TextEncoding = azito.header.TextEncoding;
const Value = azito.record.Value;

/// One use of `LIKE` or `GLOB`. Text and blobs are in the encoding of the database.
const Case = struct {
    operator: enum { like, glob } = .like,
    value: Value,
    pattern: Value,
    /// null if there is no `ESCAPE`. Only `LIKE` can have one.
    escape: ?Value = null,
    /// The answer of a sqlite3 with the old reading, if it is another one. azito has the new reading.
    old_answer: ?bool = null,

    fn sql(self: Case, arena: Allocator) ![]const u8 {
        var out: Io.Writer.Allocating = .init(arena);
        try out.writer.writeAll("SELECT ");
        try writeValue(&out.writer, self.value);
        try out.writer.writeAll(if (self.operator == .like) " LIKE " else " GLOB ");
        try writeValue(&out.writer, self.pattern);
        if (self.escape) |escape| {
            try out.writer.writeAll(" ESCAPE ");
            try writeValue(&out.writer, escape);
        }
        return out.written();
    }

    fn answer(self: Case, encoding: TextEncoding) !?bool {
        return switch (self.operator) {
            .like => azito.like.like(testing.allocator, encoding, self.value, self.pattern, self.escape),
            .glob => azito.like.glob(testing.allocator, encoding, self.value, self.pattern),
        };
    }
};

fn writeValue(out: *Io.Writer, value: Value) !void {
    switch (value) {
        .null => try out.writeAll("NULL"),
        // The parentheses keep a minus sign inside the operand.
        .integer => |integer| try out.print("({d})", .{integer}),
        .real => |real| try out.print("({e})", .{real}),
        // Written as bytes, a text can have a NUL and characters that are not valid.
        .text => |bytes| try out.print("CAST(x'{x}' AS TEXT)", .{bytes}),
        .blob => |bytes| try out.print("x'{x}'", .{bytes}),
    }
}

/// How many times each kind of answer came up.
const Seen = struct { yes: usize = 0, no: usize = 0, null: usize = 0, refused: usize = 0 };

/// How a sqlite3 reads U+FFFE and U+FFFF.
const Reading = enum {
    /// As U+FFFD.
    old,
    /// As they are.
    new,

    /// Asks `sqlite3` itself, because its version number does not say this reliably.
    fn of(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3) !Reading {
        var log: Io.Writer.Allocating = .init(arena);
        errdefer std.debug.print("{s}", .{log.written()});
        const answers = try statements.run(arena, space, sqlite3, ":memory:", &.{.{ .sql = "SELECT unicode(CAST(x'efbfbf' AS TEXT))", .columns = 1 }}, &log.writer);
        const rows = answers[0].rows;
        if (rows.len != 1 or rows[0][0] != .integer) return error.UnknownReading;
        return switch (rows[0][0].integer) {
            0xfffd => .old,
            0xffff => .new,
            else => error.UnknownReading,
        };
    }
};

/// Checks that sqlite3 and azito give the same answer, or refuse for the same reason, in a database with text in `encoding`.
/// Only a case with `old_answer` has another expected answer, and only if `sqlite3` has the old reading.
fn compare(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, reading: Reading, encoding: TextEncoding, cases: []const Case, seen: *Seen) !void {
    var log: Io.Writer.Allocating = .init(arena);
    errdefer std.debug.print("{s}", .{log.written()});

    const list = try arena.alloc(statements.Statement, cases.len + 1);
    list[0] = .{ .columns = 0, .sql = switch (encoding) {
        .utf8 => "PRAGMA encoding = 'UTF-8'",
        .utf16le => "PRAGMA encoding = 'UTF-16le'",
        .utf16be => "PRAGMA encoding = 'UTF-16be'",
    } };
    for (list[1..], cases) |*statement, case| statement.* = .{ .sql = try case.sql(arena), .columns = 1 };
    const answers = try statements.run(arena, space, sqlite3, ":memory:", list, &log.writer);
    try testing.expectEqual(null, answers[0].refusal);

    for (cases, list[1..], answers[1..]) |case, statement, expected| {
        const actual: anyerror!?bool = if (reading == .old and case.old_answer != null) case.old_answer else case.answer(encoding);
        errdefer std.debug.print("encoding: {t}\nstatement: {s}\nsqlite3: {any} {?s}\nexpected: {any}\n", .{
            encoding, statement.sql[0..@min(statement.sql.len, 1000)], expected.rows, expected.refusal, actual,
        });
        if (actual) |answer| {
            try testing.expectEqual(null, expected.refusal);
            const value: statements.Value = if (answer) |matched| .{ .integer = @intFromBool(matched) } else .null;
            try testing.expectEqualDeep(@as([]const []const statements.Value, &.{&.{value}}), expected.rows);
            if (answer) |matched| {
                if (matched) seen.yes += 1 else seen.no += 1;
            } else seen.null += 1;
        } else |err| {
            const reason = switch (err) {
                error.PatternTooLong => "LIKE or GLOB pattern too complex",
                error.InvalidEscape => "ESCAPE expression must be a single character",
                else => |e| return e,
            };
            try testing.expect(std.mem.find(u8, expected.refusal orelse return error.NotRefused, reason) != null);
            try testing.expectEqual(0, expected.rows.len);
            seen.refused += 1;
        }
    }
}

/// Changes a text from UTF-8 to `encoding`. Other values stay as they are.
fn encode(arena: Allocator, encoding: TextEncoding, value: Value) !Value {
    if (value != .text) return value;
    return .{ .text = switch (encoding) {
        .utf8 => value.text,
        .utf16le => try azito.text.utf8ToUtf16(arena, value.text, .little),
        .utf16be => try azito.text.utf8ToUtf16(arena, value.text, .big),
    } };
}

fn text(bytes: []const u8) Value {
    return .{ .text = bytes };
}

/// `unit` repeated `count` times.
fn repeat(comptime unit: []const u8, comptime count: usize) []const u8 {
    const units: [count][unit.len]u8 = @splat(unit[0..unit.len].*);
    const result = units;
    return comptime std.mem.asBytes(&result);
}

const max_len = azito.like.max_pattern_len;

const known_cases = [_]Case{
    .{ .value = text("é"), .pattern = text("É") },
    .{ .value = text("abC"), .pattern = text("ABc") },
    .{ .value = .{ .integer = 10 }, .pattern = text("1%") },
    .{ .value = .{ .integer = -10 }, .pattern = .{ .integer = -10 } },
    .{ .value = .{ .real = 1 }, .pattern = text("1.0") },
    .{ .value = text("2.5"), .pattern = .{ .real = 2.5 } },
    .{ .value = .{ .blob = "a" }, .pattern = text("a") },
    .{ .value = .{ .blob = "a\x00" }, .pattern = text("a") },
    .{ .value = .{ .blob = "\x00a" }, .pattern = text("a") },
    .{ .value = text("a"), .pattern = text("a"), .escape = text("xx") },
    .{ .value = text("a"), .pattern = text("a"), .escape = text("") },
    .{ .value = text("a"), .pattern = text("a"), .escape = text("\x00") },
    .{ .value = text("a"), .pattern = text("a"), .escape = text("x\x00y") },
    .{ .value = text("a"), .pattern = text("a"), .escape = .null },
    .{ .value = .null, .pattern = text("a"), .escape = text("xx") },
    .{ .value = text("a"), .pattern = .null, .escape = text("xx") },
    .{ .value = text("a"), .pattern = text("a%"), .escape = text("%") },
    .{ .value = text("a%"), .pattern = text("a%%"), .escape = text("%") },
    .{ .value = text("a_c"), .pattern = text("%__c"), .escape = text("_") },
    .{ .value = text("1a"), .pattern = text("11a"), .escape = .{ .integer = 1 } },
    .{ .value = text("a%"), .pattern = text("aé%"), .escape = text("é") },
    .{ .operator = .glob, .value = text("abc"), .pattern = text("a[^b]c") },
    .{ .operator = .glob, .value = text("a]c"), .pattern = text("a[]]c") },
    .{ .operator = .glob, .value = text("abc"), .pattern = text("a[^]]c") },
    .{ .operator = .glob, .value = text("abc"), .pattern = text("*[") },
    .{ .operator = .glob, .value = text("-"), .pattern = text("[a-c-e]") },
    .{ .operator = .glob, .value = text("d"), .pattern = text("[a-c-e]") },
    .{ .operator = .glob, .value = text("-"), .pattern = text("[a-]") },
    .{ .operator = .glob, .value = text("ABC"), .pattern = text("abc") },
    .{ .value = text("a\x00b"), .pattern = text("a%b") },
    .{ .value = text("a"), .pattern = text("a\x00b") },
    // Bytes that are not valid UTF-8. A character takes every continuation byte that follows, and only the last 32 bits count.
    .{ .value = text("\xfe\x85\xa1"), .pattern = text("\u{161}") },
    .{ .value = text("\xf9\x81\x82"), .pattern = text("\xf1\x81\x82") },
    .{ .value = text("\xfa\x81\x82"), .pattern = text("\u{2042}") },
    .{ .value = text("\xfd\x81\x82"), .pattern = text("\u{1042}") },
    .{ .value = text("\xfd\x81\x81\x81\x81\x81\x81\x81"), .pattern = text("\xc1\x81\x81\x81\x81\x81\x81") },
    .{ .value = text("\xc3\xa9\xa9"), .pattern = text("_") },
    .{ .value = text("\x80\x80"), .pattern = text("__") },
    .{ .value = text("\xc1\xa1"), .pattern = text("a") },
    .{ .value = text("\xc1\xa1"), .pattern = text("\u{fffd}") },
    .{ .value = text("\xed\xa0\x80"), .pattern = text("\u{fffd}") },
    .{ .value = text("\xed\xa0\x80"), .pattern = text("\u{ffff}%"), .old_answer = true },
    .{ .value = text("\u{ffff}"), .pattern = text("\u{fffd}"), .old_answer = true },
    .{ .value = text("\u{fffe}"), .pattern = text("\u{ffff}"), .old_answer = true },
    .{ .value = text("\u{fffe}"), .pattern = text("\u{fffe}") },
    .{ .operator = .glob, .value = text("\u{ffff}"), .pattern = text("[^\u{fffd}]"), .old_answer = false },
    .{ .value = text("a"), .pattern = text("a"), .escape = text("\xc3\xa9\xa9") },
    // Around the length limit. In UTF-16, that of a blob counts its own bytes, and that of a text those in UTF-8.
    .{ .value = text("a"), .pattern = text(repeat("%", max_len)) },
    .{ .value = text("a"), .pattern = text(repeat("%", max_len + 1)) },
    .{ .value = text(""), .pattern = .{ .blob = repeat("\x00", max_len) } },
    .{ .value = text(""), .pattern = .{ .blob = repeat("\x00", max_len + 1) } },
    .{ .operator = .glob, .value = .null, .pattern = text(repeat("*", max_len + 1)) },
    .{ .value = .null, .pattern = text(repeat("%", max_len + 1)), .escape = .null },
    .{ .value = text("a"), .pattern = text(repeat("%", max_len + 1)), .escape = text("xx") },
    // Wildcards that repeat over a long text.
    .{ .value = text(repeat("a", 5000)), .pattern = text(repeat("%a", 50) ++ "%b") },
    .{ .value = text(repeat("a", 5000) ++ "b"), .pattern = text(repeat("%a", 50) ++ "%b") },
    .{ .operator = .glob, .value = text(repeat("a", 5000)), .pattern = text(repeat("*[a]", 50) ++ "*[b]") },
};

/// Compares all of `known_cases` in a database with text in `encoding`.
fn compareKnown(space: Workspace, sqlite3: oracle.Sqlite3, encoding: TextEncoding) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cases = known_cases;
    for (&cases) |*case| {
        case.value = try encode(arena, encoding, case.value);
        case.pattern = try encode(arena, encoding, case.pattern);
        if (case.escape) |escape| case.escape = try encode(arena, encoding, escape);
    }
    var seen: Seen = .{};
    try compare(arena, space, sqlite3, try .of(arena, space, sqlite3), encoding, &cases, &seen);
}

test "like: known statements have the answers of sqlite3" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            for (std.enums.values(TextEncoding)) |encoding| try compareKnown(space, sqlite3, encoding);
        }
    }.run);
}

test "like: the old and the new reading of U+FFFF are told apart" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            // Each fake answers the question with its own number, whatever the real sqlite3 would say.
            for ([_]struct { []const u8, anyerror!Reading }{
                .{ "65533", .old },
                .{ "65535", .new },
                .{ "65534", error.UnknownReading },
                .{ "NULL", error.UnknownReading },
            }) |case| {
                const prologue = try std.fmt.allocPrint(arena, "sed \"s/unicode(CAST(x'efbfbf' AS TEXT))/{s}/\" | \"$REAL\" \"$@\"; exit", .{case[0]});
                const fake = try fake_sqlite3.create(arena, space, sqlite3, prologue);
                errdefer std.debug.print("answer: {s}\n", .{case[0]});
                try testing.expectEqual(case[1], @as(anyerror!Reading, Reading.of(arena, space, fake)));
            }
        }
    }.run);
}

test "like: known statements have the answers of a sqlite3 with the old reading" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            // Puts U+FFFD in place of U+FFFE and U+FFFF, as the old reading does. This works on the UTF-8 bytes only.
            const fake = try fake_sqlite3.create(arena, space, sqlite3, "sed 's/efbfb[ef]/efbfbd/g' | \"$REAL\" \"$@\"; exit");
            try testing.expectEqual(.old, try Reading.of(arena, space, fake));
            try compareKnown(space, fake, .utf8);
        }
    }.run);
}

/// Makes operands from a small set of characters, so that they often match.
const Generator = struct {
    arena: Allocator,
    random: std.Random,
    encoding: TextEncoding,

    /// The last three are not valid UTF-8: a character cut short, a continuation byte alone, and a long form of `a`.
    const characters = [_][]const u8{ "a", "b", "c", "A", "B", "-", "]", "^", "é", "É", "列", "\u{1f600}", "\xe5\x88", "\x80", "\xc1\xa1" };
    comptime {
        // U+FFFE and U+FFFF end in one of these bytes. The old and the new reading differ on them, so no operand may contain them.
        for (characters) |character| std.debug.assert(std.mem.findAny(u8, character, "\xbe\xbf") == null);
    }
    const like_marks = [_][]const u8{ "%", "%", "_", "\\", "a" };
    const glob_marks = [_][]const u8{ "*", "*", "?", "[", "[^", "[]", "]", "-" };

    fn make(self: Generator) !Case {
        const is_like = self.random.boolean();
        const marks: []const []const u8 = if (is_like) &like_marks else &glob_marks;
        const pattern = try self.string(marks, 8);
        // A value made from the pattern is close to matching it.
        const value = if (self.random.boolean()) try self.string(&.{ "a", "b" }, 10) else try self.expand(pattern);
        var case: Case = .{
            .operator = if (is_like) .like else .glob,
            .value = try self.operand(value),
            .pattern = try self.operand(pattern),
        };
        if (is_like and self.random.boolean()) {
            case.escape = try self.operand(switch (self.random.uintLessThan(u8, 8)) {
                0 => try self.string(&like_marks, 2),
                1 => self.pick(&characters),
                else => self.pick(&like_marks),
            });
        }
        return case;
    }

    fn pick(self: Generator, from: []const []const u8) []const u8 {
        return from[self.random.uintLessThan(usize, from.len)];
    }

    /// Up to `max` pieces, about half of them from `marks`.
    fn string(self: Generator, marks: []const []const u8, max: usize) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (0..self.random.uintAtMost(usize, max)) |_| {
            try out.appendSlice(self.arena, self.pick(if (self.random.boolean()) marks else &characters));
        }
        if (self.random.uintLessThan(u8, 40) == 0) try out.appendSlice(self.arena, "\x00a");
        return out.items;
    }

    /// Replaces the wildcards of `pattern` with characters, and changes the case of some letters.
    fn expand(self: Generator, pattern: []const u8) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (pattern) |byte| switch (byte) {
            '%', '*' => for (0..self.random.uintAtMost(usize, 3)) |_| try out.appendSlice(self.arena, self.pick(&characters)),
            '_', '?' => try out.appendSlice(self.arena, self.pick(&characters)),
            '\\', '[' => if (self.random.uintLessThan(u8, 4) == 0) try out.append(self.arena, byte),
            'a'...'c', 'A'...'C' => try out.append(self.arena, if (self.random.uintLessThan(u8, 4) == 0) byte ^ 0x20 else byte),
            else => try out.append(self.arena, byte),
        };
        return out.items;
    }

    /// Mostly the text itself, and sometimes a value of another type.
    fn operand(self: Generator, utf8: []const u8) !Value {
        const encoded = try encode(self.arena, self.encoding, text(utf8));
        return switch (self.random.uintLessThan(u8, 40)) {
            0 => .null,
            1 => .{ .integer = self.random.intRangeAtMost(i64, -20, 20) },
            // Versions of sqlite3 differ in the last digits of the text of a real, so use only short ones.
            2 => .{ .real = @as(f64, @floatFromInt(self.random.intRangeAtMost(i64, -20, 20))) / 4 },
            3, 4 => .{ .blob = encoded.text },
            5 => .{ .blob = utf8 },
            else => encoded,
        };
    }
};

test "like: random patterns and values have the answers of sqlite3" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var reading_arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer reading_arena.deinit();
            const reading: Reading = try .of(reading_arena.allocator(), space, sqlite3);
            var seen: Seen = .{};
            for (0..seeds.count) |seed| {
                errdefer std.debug.print("seed: {d}\n", .{seed});
                var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
                defer arena_state.deinit();
                var prng: std.Random.DefaultPrng = .init(seed);
                const encodings = std.enums.values(TextEncoding);
                const generator: Generator = .{
                    .arena = arena_state.allocator(),
                    .random = prng.random(),
                    .encoding = encodings[seed % encodings.len],
                };
                var cases: [400]Case = undefined;
                for (&cases) |*case| case.* = try generator.make();
                try compare(generator.arena, space, sqlite3, reading, generator.encoding, &cases, &seen);
            }
            // The comparison means little if one kind of answer is rare.
            errdefer std.debug.print("{any}\n", .{seen});
            for ([_]usize{ seen.yes, seen.no, seen.null, seen.refused }) |count| try testing.expect(count >= 200);
        }
    }.run);
}
