//! Splits SQL statements into tokens by the same rules as sqlite3. Whitespace and comments are
//! skipped.
//!
//! Each character of an operator becomes its own `other` token. The content of expressions is not
//! read; their tokens are used only to match up parentheses and `,`.

const std = @import("std");
const testing = std.testing;

/// The kind of a token.
pub const Tag = enum {
    /// An unquoted word. Whether it is a reserved word is not checked.
    word,
    /// Something quoted with `"`, `'`, `` ` ``, or `[`.
    quoted,
    /// A number without a sign.
    number,
    left_paren,
    right_paren,
    comma,
    semicolon,
    plus,
    minus,
    /// A blob of the form `x'00'`, and other symbols.
    other,
};

/// From `start` up to but not including `end` of `Tokenizer.source`.
pub const Token = struct {
    tag: Tag,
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
    source: []const u8,
    index: usize = 0,

    /// Returns the next token, or null if there are no more.
    pub fn next(self: *Tokenizer) Error!?Token {
        self.skipBlank();
        const start = self.index;
        const first = self.peek(0) orelse return null;
        const tag: Tag = switch (first) {
            '"', '\'', '`' => try self.quoted(first),
            '[' => blk: {
                try self.skipPast(']');
                break :blk .quoted;
            },
            '0'...'9' => try self.number(),
            '.' => if (isDigit(self.peek(1))) try self.number() else self.single(.other),
            '(' => self.single(.left_paren),
            ')' => self.single(.right_paren),
            ',' => self.single(.comma),
            ';' => self.single(.semicolon),
            '+' => self.single(.plus),
            '-' => self.single(.minus),
            '*', '/', '%', '=', '<', '>', '|', '&', '~', '?' => self.single(.other),
            '!' => blk: {
                if (self.peek(1) != '=') return error.Unreadable;
                self.index += 2;
                break :blk .other;
            },
            // The mark of a variable. Its name becomes the next token.
            '$', '@', '#', ':' => if (isWordByte(self.peek(1))) self.single(.other) else return error.Unreadable,
            'x', 'X' => if (self.peek(1) == '\'') try self.blob() else self.word(),
            else => if (isWordByte(first)) self.word() else return error.Unreadable,
        };
        return .{ .tag = tag, .start = start, .end = self.index };
    }

    fn peek(self: *const Tokenizer, offset: usize) ?u8 {
        const rest = self.source[self.index..];
        return if (offset < rest.len) rest[offset] else null;
    }

    fn single(self: *Tokenizer, tag: Tag) Tag {
        self.index += 1;
        return tag;
    }

    fn skipBlank(self: *Tokenizer) void {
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

    /// Moves from the character after the opening one to just past `close`.
    fn skipPast(self: *Tokenizer, close: u8) Error!void {
        const at = std.mem.findScalar(u8, self.source[self.index + 1 ..], close) orelse return error.Unreadable;
        self.index += at + 2;
    }

    /// Two quote characters in a row are one character of the content, not the end.
    fn quoted(self: *Tokenizer, quote: u8) Error!Tag {
        try self.skipPast(quote);
        while (self.peek(0) == quote) try self.skipPast(quote);
        return .quoted;
    }

    fn blob(self: *Tokenizer) Error!Tag {
        self.index += 1;
        const start = self.index + 1;
        try self.skipPast('\'');
        const hex = self.source[start .. self.index - 1];
        if (hex.len % 2 != 0) return error.Unreadable;
        for (hex) |byte| if (!std.ascii.isHex(byte)) return error.Unreadable;
        return .other;
    }

    fn word(self: *Tokenizer) Tag {
        while (isWordByte(self.peek(0))) self.index += 1;
        return .word;
    }

    fn number(self: *Tokenizer) Error!Tag {
        const is_hex = self.peek(0) == '0' and (self.peek(1) == 'x' or self.peek(1) == 'X') and
            if (self.peek(2)) |byte| std.ascii.isHex(byte) else false;
        if (is_hex) {
            self.index += 2;
            while (self.peek(0)) |byte| : (self.index += 1) {
                if (!std.ascii.isHex(byte) and byte != '_') break;
            }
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
        if (isWordByte(self.peek(0))) return error.Unreadable;
        return .number;
    }

    /// Also reads `_` between digits.
    fn digits(self: *Tokenizer) void {
        while (isDigit(self.peek(0)) or self.peek(0) == '_') self.index += 1;
    }
};

fn isDigit(byte: ?u8) bool {
    return std.ascii.isDigit(byte orelse return false);
}

/// Characters that can be inside a word. Every non-ASCII character can.
fn isWordByte(maybe_byte: ?u8) bool {
    const byte = maybe_byte orelse return false;
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '$' or byte >= 0x80;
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
        .{ .other, "x'00fF'" }, .{ .other, "X''" }, .{ .other, "!=" }, .{ .other, "|" }, .{ .other, "|" }, .{ .minus, "-" }, .{ .other, ">" }, .{ .other, "?" }, .{ .other, ":" }, .{ .word, "v" }, .{ .other, "." }, .{ .plus, "+" },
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
    try expectTokens(&.{ .{ .other, "/" }, .{ .other, "*" } }, "/*");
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
