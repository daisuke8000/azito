//! Tests that compare the tokens of `azito.sql_token` with the ones of the real sqlite3.
//!
//! sqlite3 cannot be asked for its tokens, but its messages quote the token where a statement goes wrong.
//! After `ROLLBACK TO x`, any token except `;` is wrong, so the message shows where the first token ends and whether it can be read.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;
const azito = @import("azito");
const dump = @import("dump.zig");
const oracle = @import("sqlite3.zig");
const Workspace = @import("workspace.zig").Workspace;
const sql_token = azito.sql_token;

const Context = struct {
    arena: Allocator,
    space: Workspace,
    sqlite3: oracle.Sqlite3,

    /// Runs `function` with each sqlite3.
    fn forEach(comptime function: fn (Context) anyerror!void) !void {
        try oracle.forEach(struct {
            fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
                var arena: std.heap.ArenaAllocator = .init(testing.allocator);
                defer arena.deinit();
                // `arena` owns the answers of sqlite3 too.
                const own: Workspace = .{ .gpa = arena.allocator(), .io = space.io, .dir = space.dir };
                try function(.{ .arena = arena.allocator(), .space = own, .sqlite3 = sqlite3 });
            }
        }.run);
    }

    /// `_` between digits can be read since 3.46.
    fn readsSeparators(self: Context) !bool {
        const output = try self.answer("SELECT sqlite_version();");
        return oracle.atLeastVersion(std.mem.trim(u8, output, "\r\n"), 3, 46);
    }

    fn answer(self: Context, sql: []const u8) ![]const u8 {
        const result = try self.sqlite3.run(self.space, ":memory:", &.{sql}, .{});
        errdefer std.debug.print("sql: {s}\nanswer: {s}{s}\n", .{ sql, result.stdout, result.stderr });
        if (!result.term.success()) return error.Sqlite3Failed;
        return result.stdout;
    }

    /// Checks that sqlite3 refuses `sql` with `message`.
    fn expectRefused(self: Context, sql: []const u8, message: []const u8) !void {
        const result = try self.sqlite3.run(self.space, ":memory:", &.{sql}, .{});
        errdefer std.debug.print("sql: {s}\nexpected: {s}\nanswer: {s}{s}\n", .{ sql, message, result.stdout, result.stderr });
        try testing.expect(!result.term.success());
        try testing.expect(std.mem.find(u8, result.stderr, message) != null);
    }

    /// Compares every token of `source` with sqlite3, up to the end or the first unreadable part.
    fn expectSameTokens(self: Context, source: []const u8) !void {
        errdefer std.debug.print("source: {s}\n", .{source});
        var tokenizer: sql_token.Tokenizer = .{ .source = source };
        while (true) {
            // Start right after the previous token, so that the blank before the next one is compared too.
            // The comment ends the word `x` without being whitespace, which would change the meaning of a vertical tab.
            const prefix = "ROLLBACK TO x/**/";
            const start = tokenizer.index;
            const token = tokenizer.next() catch |err| switch (err) {
                error.Unreadable => {
                    const span = tokenizer.unreadable.?;
                    const sql = try std.mem.concat(self.arena, u8, &.{ prefix, source[start..] });
                    return self.expectRefused(sql, try std.fmt.allocPrint(self.arena, ": unrecognized token: \"{s}\"\n", .{source[span.start..span.end]}));
                },
            };
            const is_semicolon = token != null and token.?.tag == .semicolon;
            const is_end = token == null or is_semicolon;
            // Some versions parse every statement before running the first one, and would report an error after the `;` instead.
            const sql = try std.mem.concat(self.arena, u8, &.{ prefix, source[start..if (is_semicolon) token.?.end else source.len] });
            try self.expectRefused(sql, if (is_end)
                ": no such savepoint: x\n"
            else
                try std.fmt.allocPrint(self.arena, ": near \"{s}\": syntax error\n", .{source[token.?.start..token.?.end]}));
            if (token == null) return;
        }
    }
};

test "sql_token: tokens end where those of sqlite3 end" {
    try Context.forEach(struct {
        fn run(context: Context) !void {
            for ([_][]const u8{
                "SELECT a.b, \"c\"\"d\", 'e''f', `g`, [h] FROM t;",
                "= == === < <= <> << <<= > >= >> >>= != | || ||| & && ~ + - * / %",
                "-> ->> ->>> - > - >> -->",
                "1 ! 2",
                "? ?1 ?0 ?007 ?32768 ?1a ? 1 ?-1",
                ":a @a #a $a #1 :1 $$ $a$b :a:b $列",
                "$a::b $::a :::a $a::(b) $a(b) @a(b::c)d $a(()) $a::",
                "$a(b c)",
                "$a(b\x0b)",
                "$a(b",
                "$::(a)",
                "::a",
                ": a",
                "$",
                "@",
                "#",
                "x'' X'00fF' x '00' xx'00'",
                "x'0'",
                "x'0g'0",
                "x'00",
                "x'0",
                "x'",
                "0 1.5 .5 1. 1.e5 1.5E-3 1e+5 .5.5 1..2 0x1F 0X1f 0xFFFFFFFFFFFFFFFF 0x10000000000000000",
                "9223372036854775808 -9223372036854775808",
                "0x",
                "0xg",
                "0x1g+",
                "12ab",
                "1e5x",
                "1.5e+",
                "1.a",
                "1e_5",
                "0x_1",
                "\"a",
                "'a''",
                "[a",
                "`",
                "^",
                "]",
                "{",
                "\\",
                "a /* b */ c -- d\n e --1",
                "/**/ /***/ /*/ a",
                "a /* b",
                "/*",
                "-- a",
                " \x0ba\t\x0b\x0b\x0c\r\nb",
                "\x0b",
                "\xef\xbb\xbfa \xef\xbb\xbf b\xef\xbb\xbf \xef\xbb \xff",
            }) |source| try context.expectSameTokens(source);

            if (!try context.readsSeparators()) return;
            for ([_][]const u8{ "1_0 1__0 1_ 1_.5 1._5 1.5_ 1_e5 1e5_ 0x1_F 0x1_ 0x1__F", "1_a", "0x1_g" }) |source| {
                try context.expectSameTokens(source);
            }
        }
    }.run);
}

test "sql_token: random sources split as in sqlite3" {
    try Context.forEach(struct {
        fn run(context: Context) !void {
            const pieces = [_][]const u8{
                "-",            "-",    "->",   ">",  ">",  "<",  "=", "=",  "!",  "!=", "|", "|", "&", "/",  "*",    "/*", "*/", "--", "'", "'",
                "x",            "x'",   "00'",  "\"", "[",  "]",  "`", "a",  "b1", "$",  "$", ":", ":", ":",  "::",   "@",  "#",  "?",  "?", "(",
                ")",            ".",    ".",    "0",  "0x", "12", "e", "E5", "+",  ";",  " ", " ", " ", "\n", "\x0b",
                "列",
                "\xef\xbb\xbf", "\xff", "\xef", "^",
                // The rest only where the version can read `_` between digits.
                 "_",  "_",
            };
            const piece_count = if (try context.readsSeparators()) pieces.len else pieces.len - 2;
            var prng: std.Random.DefaultPrng = .init(5);
            const random = prng.random();
            for (0..200) |_| {
                var source: std.ArrayList(u8) = .empty;
                for (0..random.intRangeAtMost(usize, 1, 8)) |_| try source.appendSlice(context.arena, pieces[random.uintLessThan(usize, piece_count)]);
                try context.expectSameTokens(source.items);
            }
        }
    }.run);
}

test "sql_token: numbers have the values and refusals of sqlite3" {
    try Context.forEach(struct {
        fn run(context: Context) !void {
            for ([_][]const u8{
                "0",                  "007",                "9223372036854775807", "9223372036854775808",   "123456789012345678901234567890",
                "1.",                 ".5",                 "0.1",                 "1.5e-3",                "1e999",
                "5e-324",             "0x0",                "0X1f",                "0x7fffffffffffffff",    "0x8000000000000000",
                "0x8000000000000001", "0xFFFFFFFFFFFFFFFF", "0x10000000000000000", "0x0000000000000000001", "9223372036854775809",
            }) |raw| try expectSameNumber(context, raw);

            if (!try context.readsSeparators()) return;
            for ([_][]const u8{
                "1_0",  "1_0.2_5e+1_0", "0x1_F", "9_223372036854775808", "0x1_0000000000000000",
                "1__0", "1_",           "1_.5",  "1._5",                 "1.5_",
                "1_e5", "1e5_",         "0x1_",  "0x1__F",
            }) |raw| try expectSameNumber(context, raw);
        }

        /// Compares the value of `raw` with and without a `-` in front of it.
        fn expectSameNumber(context: Context, raw: []const u8) !void {
            const arena = context.arena;
            for ([_][]const u8{ "", "-" }) |sign| {
                errdefer std.debug.print("number: {s}{s}\n", .{ sign, raw });
                const literal = try std.mem.concat(arena, u8, &.{ sign, raw });
                const number = sql_token.readNumber(arena, raw, sign.len > 0) catch |err| {
                    const message = switch (err) {
                        error.Unreadable => try std.fmt.allocPrint(arena, ": unrecognized token: \"{s}\"\n", .{raw}),
                        // The message leaves out every `_`.
                        error.HexTooBig => try std.fmt.allocPrint(arena, ": hex literal too big: {s}\n", .{try std.mem.replaceOwned(u8, arena, literal, "_", "")}),
                        error.OutOfMemory => |e| return e,
                    };
                    try context.expectRefused(try std.fmt.allocPrint(arena, "SELECT {s};", .{literal}), message);
                    continue;
                };
                const expected = switch (number.value) {
                    .integer => |integer| try std.fmt.allocPrint(arena, "integer:{d}\n", .{integer}),
                    .real => |real| try std.fmt.allocPrint(arena, "real:{X:0>16}\n", .{@as(u64, @bitCast(real))}),
                    .null, .text, .blob => return error.NotANumber,
                };
                var sql: Io.Writer.Allocating = .init(arena);
                try sql.writer.writeAll("SELECT ");
                // In parentheses, because `-1` is not one term.
                try dump.writeValueSql(&sql.writer, try std.fmt.allocPrint(arena, "({s})", .{literal}));
                try testing.expectEqualStrings(expected, try context.answer(sql.written()));
            }
        }
    }.run);
}

test "sql_token: a variable has the number that sqlite3 gives it" {
    try Context.forEach(struct {
        fn run(context: Context) !void {
            // The highest number allowed differs between builds, so only numbers below all of those limits are compared.
            for ([_][]const u8{ "?1", "?007", "?999", "?0", "?00", "?99999999999999999999" }) |raw| {
                errdefer std.debug.print("variable: {s}\n", .{raw});
                if (sql_token.variableNumber(raw)) |number| {
                    const program = try context.answer(try std.fmt.allocPrint(context.arena, "EXPLAIN SELECT {s};", .{raw}));
                    // The operand after the name of the operation is the number.
                    var words = std.mem.tokenizeAny(u8, program, " |\r\n");
                    while (words.next()) |word| {
                        if (std.mem.eql(u8, word, "Variable")) break;
                    } else return error.NoVariable;
                    try testing.expectEqual(number.?, try std.fmt.parseInt(u32, words.next().?, 10));
                } else |err| switch (err) {
                    error.VariableOutOfRange => try context.expectRefused(
                        try std.fmt.allocPrint(context.arena, "SELECT {s};", .{raw}),
                        ": variable number must be between ?1 and ?",
                    ),
                }
            }
        }
    }.run);
}
