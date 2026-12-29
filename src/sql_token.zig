//! Splits SQL statements into tokens by the same rules as sqlite3. Whitespace and comments are
//! skipped.
//!
//! What a sequence of tokens means is not read here. Only the value of a single number and the
//! number of a single variable are.

const std = @import("std");
const Allocator = std.mem.Allocator;
const real_text = @import("real_text.zig");
const Value = @import("record.zig").Value;
const testing = std.testing;

/// The kind of a token.
pub const Tag = enum {
    /// An unquoted word. Whether it is a reserved word is not checked.
    word,
    /// Something quoted with `"`, `'`, `` ` ``, or `[`.
    quoted,
    /// A number without a sign. `readNumber` gives its value, and refuses a `_` in a wrong place.
    number,
    /// A blob of the form `x'00'`.
    blob,
    /// `?`, `?1`, `:name`, `@name`, `#name`, or `$name`. The last four can also contain `::`, and end
    /// with something in parentheses.
    variable,
    left_paren,
    right_paren,
    comma,
    semicolon,
    dot,
    plus,
    minus,
    star,
    slash,
    percent,
    /// `=` or `==`.
    equal,
    /// `!=` or `<>`.
    not_equal,
    less,
    less_equal,
    greater,
    greater_equal,
    /// `<<`
    shift_left,
    /// `>>`
    shift_right,
    ampersand,
    pipe,
    /// `||`
    concat,
    tilde,
    /// `->`
    arrow,
    /// `->>`
    long_arrow,
};

/// From `start` up to but not including `end` of `Tokenizer.source`.
pub const Token = struct {
    tag: Tag,
    start: usize,
    end: usize,
};

/// A part of `Tokenizer.source`, from `start` up to but not including `end`.
pub const Span = struct {
    start: usize,
    end: usize,
};

/// The errors of splitting into tokens.
pub const Error = error{
    /// There is an unclosed quote, or a character that cannot start any token.
    Unreadable,
};

/// Splits a statement into tokens from its start.
pub const Tokenizer = struct {
    /// sqlite3 reads a statement only up to the first NUL. Here a NUL is a character like any other,
    /// so cut the statement there first.
    source: []const u8,
    index: usize = 0,
    /// The bytes that `next` could not read when it returned `error.Unreadable`. They are the same
    /// as in the `unrecognized token` message of sqlite3.
    unreadable: ?Span = null,

    /// Returns the next token, or null if there are no more. After an error, `unreadable` tells
    /// where it is, and calling this again gives the same error.
    pub fn next(self: *Tokenizer) Error!?Token {
        self.skipBlank();
        const start = self.index;
        const first = self.peek(0) orelse return null;
        const tag = self.scan(first) orelse {
            self.unreadable = .{ .start = start, .end = self.index };
            self.index = start;
            return error.Unreadable;
        };
        return .{ .tag = tag, .start = start, .end = self.index };
    }

    /// Moves past the token that starts with `first`. Returns null if it is unreadable, after moving
    /// past the bytes that belong to it.
    fn scan(self: *Tokenizer, first: u8) ?Tag {
        return switch (first) {
            '"', '\'', '`' => self.quoted(first),
            '[' => if (self.skipPast(']')) .quoted else null,
            '0'...'9' => self.number(),
            '.' => if (isDigit(self.peek(1))) self.number() else self.symbol(1, .dot),
            '(' => self.symbol(1, .left_paren),
            ')' => self.symbol(1, .right_paren),
            ',' => self.symbol(1, .comma),
            ';' => self.symbol(1, .semicolon),
            '+' => self.symbol(1, .plus),
            '-' => if (self.peek(1) != '>')
                self.symbol(1, .minus)
            else if (self.peek(2) == '>') self.symbol(3, .long_arrow) else self.symbol(2, .arrow),
            '*' => self.symbol(1, .star),
            '/' => self.symbol(1, .slash),
            '%' => self.symbol(1, .percent),
            '=' => self.symbol(if (self.peek(1) == '=') 2 else 1, .equal),
            '!' => if (self.peek(1) == '=') self.symbol(2, .not_equal) else self.symbol(1, null),
            '<' => switch (self.peek(1) orelse 0) {
                '=' => self.symbol(2, .less_equal),
                '>' => self.symbol(2, .not_equal),
                '<' => self.symbol(2, .shift_left),
                else => self.symbol(1, .less),
            },
            '>' => switch (self.peek(1) orelse 0) {
                '=' => self.symbol(2, .greater_equal),
                '>' => self.symbol(2, .shift_right),
                else => self.symbol(1, .greater),
            },
            '|' => if (self.peek(1) == '|') self.symbol(2, .concat) else self.symbol(1, .pipe),
            '&' => self.symbol(1, .ampersand),
            '~' => self.symbol(1, .tilde),
            '?' => blk: {
                self.index += 1;
                while (isDigit(self.peek(0))) self.index += 1;
                break :blk .variable;
            },
            '$', '@', '#', ':' => self.namedVariable(),
            'x', 'X' => if (self.peek(1) == '\'') self.blob() else self.word(),
            else => if (isWordByte(first)) self.word() else self.symbol(1, null),
        };
    }

    fn peek(self: *const Tokenizer, offset: usize) ?u8 {
        const rest = self.source[self.index..];
        return if (offset < rest.len) rest[offset] else null;
    }

    fn symbol(self: *Tokenizer, len: usize, tag: ?Tag) ?Tag {
        self.index += len;
        return tag;
    }

    /// Moves to the start of the next token, or to the end if there are no more.
    pub fn skipBlank(self: *Tokenizer) void {
        while (true) {
            const rest = self.source[self.index..];
            if (rest.len == 0) return;
            if (std.mem.startsWith(u8, rest, "--")) {
                self.index += std.mem.findScalar(u8, rest, '\n') orelse rest.len;
            } else if (std.mem.startsWith(u8, rest, "/*") and rest.len > 2) {
                // As in sqlite3, an unclosed comment runs to the end of the statement.
                self.index += if (std.mem.find(u8, rest[2..], "*/")) |at| at + 4 else rest.len;
            } else if (std.mem.startsWith(u8, rest, "\xef\xbb\xbf")) {
                // A BOM is whitespace unless it is in the middle of a word.
                self.index += 3;
            } else switch (rest[0]) {
                ' ', '\t', '\n', '\r', '\x0c' => {
                    self.index += 1;
                    // A vertical tab is whitespace only when it follows other whitespace.
                    while (self.peek(0) == '\x0b') self.index += 1;
                },
                else => return,
            }
        }
    }

    /// Moves from the opening character to just past `close`. If there is none, moves to the end and
    /// returns false.
    fn skipPast(self: *Tokenizer, close: u8) bool {
        const at = std.mem.findScalarPos(u8, self.source, self.index + 1, close);
        self.index = if (at) |found| found + 1 else self.source.len;
        return at != null;
    }

    /// Two quote characters in a row are one character of the content, not the end.
    fn quoted(self: *Tokenizer, quote: u8) ?Tag {
        while (self.skipPast(quote)) {
            if (self.peek(0) != quote) return .quoted;
        }
        return null;
    }

    fn blob(self: *Tokenizer) ?Tag {
        self.index += 2;
        const start = self.index;
        while (isHexDigit(self.peek(0))) self.index += 1;
        const is_even = (self.index - start) % 2 == 0;
        if (is_even and self.peek(0) == '\'') return self.symbol(1, .blob);
        // The unreadable part goes on to the closing quote.
        self.index -= 1;
        _ = self.skipPast('\'');
        return null;
    }

    /// The name of the variable has at least one character. `::` can be anywhere around it, and
    /// something in parentheses without whitespace can follow it, as in the variables of Tcl.
    fn namedVariable(self: *Tokenizer) ?Tag {
        self.index += 1;
        var has_name = false;
        while (self.peek(0)) |byte| {
            if (isWordByte(byte)) {
                has_name = true;
                self.index += 1;
            } else if (byte == ':' and self.peek(1) == ':') {
                self.index += 2;
            } else if (byte == '(' and has_name) {
                while (self.peek(0)) |inner| {
                    if (std.ascii.isWhitespace(inner)) return null;
                    self.index += 1;
                    if (inner == ')') return .variable;
                }
                return null;
            } else break;
        }
        return if (has_name) .variable else null;
    }

    fn word(self: *Tokenizer) Tag {
        while (isWordByte(self.peek(0))) self.index += 1;
        return .word;
    }

    fn number(self: *Tokenizer) ?Tag {
        const is_hex = self.peek(0) == '0' and (self.peek(1) == 'x' or self.peek(1) == 'X') and
            isHexDigit(self.peek(2));
        if (is_hex) {
            self.index += 2;
            while (isHexDigit(self.peek(0)) or self.peek(0) == '_') self.index += 1;
        } else {
            self.digits();
            if (self.peek(0) == '.') {
                self.index += 1;
                self.digits();
            }
            if (self.peek(0) == 'e' or self.peek(0) == 'E') {
                const sign_len: usize = @intFromBool(self.peek(1) == '+' or self.peek(1) == '-');
                if (isDigit(self.peek(1 + sign_len))) {
                    self.index += 1 + sign_len;
                    self.digits();
                }
            }
        }
        // Something like `12ab` is neither a number nor a word.
        if (!isWordByte(self.peek(0))) return .number;
        _ = self.word();
        return null;
    }

    /// Also reads `_` between digits.
    fn digits(self: *Tokenizer) void {
        while (isDigit(self.peek(0)) or self.peek(0) == '_') self.index += 1;
    }
};

fn isDigit(byte: ?u8) bool {
    return std.ascii.isDigit(byte orelse return false);
}

fn isHexDigit(byte: ?u8) bool {
    return std.ascii.isHex(byte orelse return false);
}

/// Characters that can be inside a word. Every non-ASCII character can.
pub fn isWordByte(maybe_byte: ?u8) bool {
    const byte = maybe_byte orelse return false;
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '$' or byte >= 0x80;
}

/// The value of a number.
pub const Number = struct {
    /// An integer or a real number.
    value: Value,
    /// For a decimal integer that does not fit in 64 bits, its sign and digits without `_`. The
    /// value is then a real number.
    wide_digits: ?[]const u8 = null,
};

/// The errors of reading the value of a number.
pub const NumberError = Allocator.Error || error{
    /// There is a `_` that is not between two digits. sqlite3 calls this an unrecognized token.
    Unreadable,
    /// A hexadecimal number that does not fit in 64 bits.
    HexTooBig,
};

/// Reads the value of `raw`, the text of a `number` token. `negative` tells whether there is a `-`
/// in front of it. The sign is needed here because 9223372036854775808 is an integer only with it.
pub fn readNumber(arena: Allocator, raw: []const u8, negative: bool) NumberError!Number {
    const is_hex = raw.len > 2 and std.ascii.toLower(raw[1]) == 'x';
    const isDigitHere = if (is_hex) &isHexDigit else &isDigit;
    var signed: std.ArrayList(u8) = try .initCapacity(arena, raw.len + 1);
    if (negative) signed.appendAssumeCapacity('-');
    const sign_len = signed.items.len;
    for (raw, 0..) |byte, i| {
        if (byte != '_') {
            signed.appendAssumeCapacity(byte);
            continue;
        }
        if (i == 0 or i + 1 == raw.len or !isDigitHere(raw[i - 1]) or !isDigitHere(raw[i + 1])) return error.Unreadable;
    }
    const text = signed.items;
    if (is_hex) {
        const bits = std.fmt.parseInt(u64, text[sign_len + 2 ..], 16) catch |err| switch (err) {
            error.Overflow => return error.HexTooBig,
            error.InvalidCharacter => return error.Unreadable,
        };
        const integer: i64 = @bitCast(bits);
        return .{ .value = .{ .integer = if (negative) std.math.negate(integer) catch return error.HexTooBig else integer } };
    }
    const is_integer = std.mem.findAny(u8, text, ".eE") == null;
    if (is_integer) {
        if (std.fmt.parseInt(i64, text, 10)) |integer| return .{ .value = .{ .integer = integer } } else |_| {}
    }
    const real = real_text.parse(text) catch return error.Unreadable;
    return .{ .value = .{ .real = real }, .wide_digits = if (is_integer) text else null };
}

/// The error of reading the number of a variable.
pub const VariableError = error{
    /// The number is 0 or does not fit in 32 bits.
    VariableOutOfRange,
};

/// Reads the number of `raw`, the text of a `variable` token. Returns null if it has no number, as
/// in `?` or `:name`. The highest number that sqlite3 allows is a setting that differs between
/// builds, so checking it is up to the caller.
pub fn variableNumber(raw: []const u8) VariableError!?u32 {
    if (raw.len < 2 or raw[0] != '?') return null;
    const number = std.fmt.parseInt(u32, raw[1..], 10) catch return error.VariableOutOfRange;
    return if (number == 0) error.VariableOutOfRange else number;
}

const Expected = struct { Tag, []const u8 };

fn expectTokens(expected: []const Expected, source: []const u8) !void {
    errdefer std.debug.print("source: {s}\n", .{source});
    var tokenizer: Tokenizer = .{ .source = source };
    for (expected) |want| {
        const token = (try tokenizer.next()) orelse return error.TooFewTokens;
        try testing.expectEqualStrings(want[1], source[token.start..token.end]);
        try testing.expectEqual(want[0], token.tag);
    }
    try testing.expectEqual(null, try tokenizer.next());
}

test "sql_token: words, quotes and symbols are separated" {
    try expectTokens(&.{
        .{ .word, "CREATE" }, .{ .word, "a$1" }, .{ .left_paren, "(" },
        .{ .word, "列" },
        .{ .comma, "," },     .{ .word, "x" },   .{ .right_paren, ")" },
        .{ .semicolon, ";" },
    }, "CREATE a$1(列,x);");
    try expectTokens(&.{
        .{ .quoted, "\"a\"\"b\"" }, .{ .quoted, "'it''s'" }, .{ .quoted, "`q```" }, .{ .quoted, "[a\"[b]" }, .{ .quoted, "''" }, .{ .quoted, "\"\"" }, .{ .quoted, "[]" },
    }, "\"a\"\"b\"'it''s'`q```[a\"[b]'' \"\"[]");
    try expectTokens(&.{
        .{ .blob, "x'00fF'" }, .{ .blob, "X''" }, .{ .not_equal, "!=" }, .{ .concat, "||" }, .{ .arrow, "->" }, .{ .variable, "?" }, .{ .variable, ":v" }, .{ .dot, "." }, .{ .plus, "+" },
    }, "x'00fF' X'' != || -> ? :v . +");
}

test "sql_token: numbers end where sqlite3 ends them" {
    try expectTokens(&.{
        .{ .number, "0" }, .{ .number, "12" }, .{ .number, "1.5" }, .{ .number, ".5e-3" }, .{ .number, "1.E+2" }, .{ .number, "0x1F" }, .{ .number, "1_0" }, .{ .minus, "-" }, .{ .number, "3" },
    }, "0 12 1.5 .5e-3 1.E+2 0x1F 1_0 -3");
}

test "sql_token: comments and blanks are skipped" {
    try expectTokens(&.{ .{ .word, "a" }, .{ .word, "b" }, .{ .word, "c" }, .{ .minus, "-" }, .{ .word, "d" } }, "a--\"x\n\t/*'*/b/***/ \x0b\r\x0cc - \xef\xbb\xbfd /* no end");
    try expectTokens(&.{}, "");
    try expectTokens(&.{}, " -- no newline");
    try expectTokens(&.{}, "/*/");
    try expectTokens(&.{ .{ .slash, "/" }, .{ .star, "*" } }, "/*");
    // A BOM in the middle of a word is a character of the word.
    try expectTokens(&.{.{ .word, "a\xef\xbb\xbf" }}, "a\xef\xbb\xbf");
}

test "sql_token: bytes that begin no token are errors" {
    for ([_][]const u8{
        "\"a", "'a''", "`", "[a", "x'0'", "x'0g'", "x'00", "12ab", "0x", "1e5x", "!", "$", "#", ":", "{", "}", "]", "^", "\\", "\x00", "\x01", "\x0b", "\x7f",
    }) |source| {
        errdefer std.debug.print("source: {s}\n", .{source});
        var tokenizer: Tokenizer = .{ .source = source };
        try testing.expectError(error.Unreadable, tokenizer.next());
    }
}

test "sql_token: the longest operator is one token" {
    try expectTokens(&.{
        .{ .equal, "=" },        .{ .equal, "==" },      .{ .equal, "=" }, .{ .not_equal, "<>" }, .{ .less, "<" },
        .{ .less_equal, "<=" },  .{ .shift_left, "<<" }, .{ .less, "<" },  .{ .greater, ">" },    .{ .greater_equal, ">=" },
        .{ .shift_right, ">>" }, .{ .greater, ">" },     .{ .pipe, "|" },  .{ .concat, "||" },    .{ .pipe, "|" },
        .{ .long_arrow, "->>" }, .{ .arrow, "->" },      .{ .equal, "=" }, .{ .minus, "-" },      .{ .greater, ">" },
        .{ .ampersand, "&" },    .{ .ampersand, "&" },   .{ .tilde, "~" }, .{ .star, "*" },       .{ .slash, "/" },
        .{ .percent, "%" },
    }, "= === <> < <=<<< > >=>>> | ||| ->> ->= - > && ~*/%");
}

test "sql_token: a variable is one token with its name or number" {
    try expectTokens(&.{
        .{ .variable, "?1" },    .{ .variable, "?" },     .{ .number, "2" },        .{ .variable, "?3" },     .{ .word, "a" },
        .{ .variable, ":name" }, .{ .variable, "@1" },    .{ .variable, "#a" },
        .{ .variable, "$列" },
        .{ .variable, "$$a" },   .{ .variable, "$a::b" }, .{ .variable, "$::a::" }, .{ .variable, "$a(b')" }, .{ .variable, "$a" },
        .{ .left_paren, "(" },   .{ .right_paren, ")" },  .{ .variable, "$a" },     .{ .variable, ":b" },
    }, "?1? 2 ?3a :name @1 #a $列 $$a $a::b $::a:: $a(b') $a () $a:b");
}

test "sql_token: an error tells which bytes are unreadable" {
    // The answers are the texts in the messages of sqlite3 3.55.
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "SELECT 1 ", "!", " 2" },
        .{ "a /* ^ */ ", "^", "^" },
        .{ "a ", "12ab", "+1" },
        .{ "a ", "1.5e", "+" },
        .{ "a ", "0x1g", "" },
        .{ "a ", "'b'' c", "" },
        .{ "a ", "[b", "" },
        .{ "a ", "x'0'", "'" },
        .{ "a ", "x'0g'", "b" },
        .{ "a ", "x'00", "" },
        .{ "a ", "x'", "" },
        .{ "a ", ":", " b" },
        .{ "a ", "$::", "(b)" },
        .{ "a ", "$b(c", " d)" },
        .{ "a ", "$b(c", "" },
    }) |case| {
        const before, const bad, const after = case;
        const source = try std.mem.concat(testing.allocator, u8, &.{ before, bad, after });
        defer testing.allocator.free(source);
        errdefer std.debug.print("source: {s}\n", .{source});
        var tokenizer: Tokenizer = .{ .source = source };
        const span: Span = .{ .start = before.len, .end = before.len + bad.len };
        while (tokenizer.next()) |token| try testing.expect(token != null) else |err| try testing.expectEqual(error.Unreadable, err);
        try testing.expectEqual(span, tokenizer.unreadable);
        // Asking again does not skip it.
        try testing.expectError(error.Unreadable, tokenizer.next());
        try testing.expectEqual(span, tokenizer.unreadable);
    }
}

test "sql_token: a number is read as sqlite3 reads it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]struct { []const u8, NumberError!Number }{
        .{ "0xFFFFFFFFFFFFFFFF", .{ .value = .{ .integer = -1 } } },
        .{ "0X0_0000000000000001F", .{ .value = .{ .integer = 31 } } },
        .{ "0x10000000000000000", error.HexTooBig },
        .{ "-0x7fffffffffffffff", .{ .value = .{ .integer = -std.math.maxInt(i64) } } },
        .{ "-0x8000000000000000", error.HexTooBig },
        .{ "9223372036854775807", .{ .value = .{ .integer = std.math.maxInt(i64) } } },
        .{ "9223372036854775808", .{ .value = .{ .real = 0x1p63 }, .wide_digits = "9223372036854775808" } },
        .{ "-9223372036854775808", .{ .value = .{ .integer = std.math.minInt(i64) } } },
        .{ "-9_223372036854775809", .{ .value = .{ .real = -0x1p63 }, .wide_digits = "-9223372036854775809" } },
        .{ "1_0.2_5e+0_1", .{ .value = .{ .real = 102.5 } } },
        .{ "1.", .{ .value = .{ .real = 1 } } },
        .{ "1__0", error.Unreadable },
        .{ "1_", error.Unreadable },
        .{ "1_.5", error.Unreadable },
        .{ "1._5", error.Unreadable },
        .{ "1_e5", error.Unreadable },
        .{ "0x1_", error.Unreadable },
    }) |case| {
        errdefer std.debug.print("number: {s}\n", .{case[0]});
        const raw = std.mem.cutPrefix(u8, case[0], "-");
        // Every one of them is a single token, even the refused ones.
        try expectTokens(&.{.{ .number, raw orelse case[0] }}, raw orelse case[0]);
        try testing.expectEqualDeep(case[1], readNumber(arena.allocator(), raw orelse case[0], raw != null));
    }
}

test "sql_token: only a variable with a number has one, and it is not 0" {
    for ([_]struct { []const u8, VariableError!?u32 }{
        .{ "?", null },
        .{ ":1", null },
        .{ "?1", 1 },
        .{ "?007", 7 },
        .{ "?32768", 32768 },
        .{ "?4294967295", 4294967295 },
        .{ "?4294967296", error.VariableOutOfRange },
        .{ "?0", error.VariableOutOfRange },
        .{ "?00", error.VariableOutOfRange },
    }) |case| {
        errdefer std.debug.print("variable: {s}\n", .{case[0]});
        try expectTokens(&.{.{ .variable, case[0] }}, case[0]);
        try testing.expectEqual(case[1], variableNumber(case[0]));
    }
}
