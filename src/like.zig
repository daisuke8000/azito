//! Matches text against the patterns of `LIKE` and `GLOB`, with the same answers as sqlite3.
//!
//! The rules follow `likeFunc` and `patternCompare` in `src/func.c` of SQLite, which is in the
//! public domain. Text ends at its first NUL. Bytes that are not valid UTF-8 are not refused; they
//! are split into characters the way sqlite3 does it.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const TextEncoding = @import("header.zig").TextEncoding;
const Value = @import("record.zig").Value;
const real_text = @import("real_text.zig");
const text_encoding = @import("text.zig");
const testing = std.testing;

/// The length in bytes of the longest pattern that is accepted. This is the default limit of
/// sqlite3. The length is that of the UTF-8 text, or of the blob if the pattern is one, and bytes
/// after a NUL count too.
pub const max_pattern_len = 50_000;

/// The reasons why sqlite3 refuses to match.
pub const Error = error{
    /// "LIKE or GLOB pattern too complex": the pattern is longer than `max_pattern_len`.
    PatternTooLong,
    /// "ESCAPE expression must be a single character".
    InvalidEscape,
};

/// The answer of `value LIKE pattern ESCAPE escape`. null means NULL, and NaN counts as NULL. ASCII
/// letters match in either case. Without an `ESCAPE`, `escape` is null, which is not the same as the value `.null`.
///
/// Text and blobs are in `encoding`, the encoding of the database. `gpa` is used only during the
/// call.
pub fn like(
    gpa: Allocator,
    encoding: TextEncoding,
    value: Value,
    pattern: Value,
    escape: ?Value,
) (Error || Allocator.Error)!?bool {
    const pattern_text: Text = try .init(gpa, encoding, pattern);
    defer pattern_text.deinit(gpa);
    // sqlite3 refuses a bad pattern or escape even when the answer would be NULL.
    try checkLength(pattern, pattern_text);

    var syntax: Syntax = .{ .any_run = '%', .any_one = '_', .ignore_case = true };
    if (escape) |given| {
        const escape_text: Text = try .init(gpa, encoding, given);
        defer escape_text.deinit(gpa);
        var reader: Reader = .init(escape_text.bytes orelse return null);
        const character = reader.next() orelse return error.InvalidEscape;
        if (reader.next() != null) return error.InvalidEscape;
        syntax.escape = character;
        // As the escape, a wildcard loses its own meaning.
        if (character == syntax.any_run) syntax.any_run = null;
        if (character == syntax.any_one) syntax.any_one = null;
    }
    return matchValue(gpa, encoding, syntax, value, pattern_text);
}

/// The answer of `value GLOB pattern`. null means NULL, and NaN counts as NULL. Upper and lower case
/// differ.
///
/// Text and blobs are in `encoding`, the encoding of the database. `gpa` is used only during the
/// call. There is no escape, because sqlite3 has no `GLOB` that takes an `ESCAPE`.
pub fn glob(
    gpa: Allocator,
    encoding: TextEncoding,
    value: Value,
    pattern: Value,
) (Error || Allocator.Error)!?bool {
    const pattern_text: Text = try .init(gpa, encoding, pattern);
    defer pattern_text.deinit(gpa);
    try checkLength(pattern, pattern_text);
    return matchValue(gpa, encoding, .{ .any_run = '*', .any_one = '?', .set = '[' }, value, pattern_text);
}

fn checkLength(pattern: Value, pattern_text: Text) Error!void {
    const len = switch (pattern) {
        .blob => |bytes| bytes.len,
        else => if (pattern_text.bytes) |bytes| bytes.len else 0,
    };
    if (len > max_pattern_len) return error.PatternTooLong;
}

fn matchValue(gpa: Allocator, encoding: TextEncoding, syntax: Syntax, value: Value, pattern: Text) Allocator.Error!?bool {
    const pattern_bytes = pattern.bytes orelse return null;
    const value_text: Text = try .init(gpa, encoding, value);
    defer value_text.deinit(gpa);
    var pattern_reader: Reader = .init(pattern_bytes);
    var value_reader: Reader = .init(value_text.bytes orelse return null);
    return matches(syntax, &pattern_reader, &value_reader);
}

/// A value converted to UTF-8 text.
const Text = struct {
    /// null if the value is NULL or NaN.
    bytes: ?[]const u8,
    /// The part to free, if the bytes are not those of the value itself.
    owned: []const u8 = "",

    fn init(gpa: Allocator, encoding: TextEncoding, value: Value) Allocator.Error!Text {
        switch (value) {
            .null => return .{ .bytes = null },
            .integer => |integer| return .fromOwned(try std.fmt.allocPrint(gpa, "{d}", .{integer})),
            .real => |real| {
                // sqlite3 has no NaN. It turns one into NULL.
                if (std.math.isNan(real)) return .{ .bytes = null };
                var arena: std.heap.ArenaAllocator = .init(gpa);
                defer arena.deinit();
                return .fromOwned(try gpa.dupe(u8, try real_text.format(arena.allocator(), real)));
            },
            // sqlite3 reads the bytes of a blob as text of the database.
            .text, .blob => |bytes| {
                if (encoding == .utf8) return .{ .bytes = bytes };
                return .fromOwned(try text_encoding.toUtf8(gpa, bytes, encoding));
            },
        }
    }

    fn fromOwned(bytes: []const u8) Text {
        return .{ .bytes = bytes, .owned = bytes };
    }

    fn deinit(self: Text, gpa: Allocator) void {
        gpa.free(self.owned);
    }
};

/// The characters with a special meaning in a pattern. null if there is no such character.
const Syntax = struct {
    /// Matches any number of characters.
    any_run: ?u32,
    /// Matches one character.
    any_one: ?u32,
    /// Starts a set of characters, which ends at `]`.
    set: ?u32 = null,
    /// Takes away the special meaning of the next character.
    escape: ?u32 = null,
    /// Whether ASCII letters match in either case.
    ignore_case: bool = false,
};

/// Reads the characters of a text up to its end or its first NUL.
const Reader = struct {
    bytes: []const u8,
    index: usize = 0,
    /// How many bytes were read, counting again those that were read again. Only tests need it.
    work: if (builtin.is_test) usize else void = if (builtin.is_test) 0 else {},

    fn init(bytes: []const u8) Reader {
        return .{ .bytes = bytes };
    }

    fn peek(self: *const Reader) ?u8 {
        if (self.index == self.bytes.len or self.bytes[self.index] == 0) return null;
        return self.bytes[self.index];
    }

    /// Returns the next character, or null at the end. The result can be larger than any character
    /// of Unicode, because sqlite3 reads as many continuation bytes as there are. A surrogate, or a
    /// long form of an ASCII character, becomes U+FFFD. U+FFFE and U+FFFF stay as they
    /// are, as in sqlite3 since 3.54.1.
    fn next(self: *Reader) ?u32 {
        const first = self.peek() orelse return null;
        const start = self.index;
        defer if (builtin.is_test) {
            self.work += self.index - start;
        };
        self.index += 1;
        // A continuation byte without a first byte is a character of its own.
        if (first < 0xc0) return first;
        var character: u32 = switch (first) {
            0xc0...0xdf => first & 0x1f,
            0xe0...0xef => first & 0x0f,
            0xf0...0xf7 => first & 0x07,
            0xf8...0xfb => first & 0x03,
            0xfc...0xfd => first & 0x01,
            else => 0,
        };
        while (self.index < self.bytes.len and self.bytes[self.index] & 0xc0 == 0x80) : (self.index += 1) {
            character = character << 6 | (self.bytes[self.index] & 0x3f);
        }
        const invalid = character < 0x80 or (character >= 0xd800 and character <= 0xdfff);
        return if (invalid) std.unicode.replacement_character else character;
    }
};

/// Whether all of `value` matches `pattern`.
///
/// On a mismatch, this goes back only to the last wildcard that matches a run, and lets it take one
/// more character. Going back to an earlier one cannot help, because the last one can take
/// everything that the earlier one could. So each character of the value starts at most one pass
/// over the pattern.
fn matches(syntax: Syntax, pattern: *Reader, value: *Reader) bool {
    // The places right after the last such wildcard, and after the characters that it has taken.
    var retry: ?struct { pattern_index: usize, value_index: usize } = null;
    while (true) {
        if (pattern.peek() == null) {
            // A wildcard at the end takes the rest of the value.
            if (value.peek() == null) return true;
            if (retry) |place| if (place.pattern_index == pattern.index) return true;
        } else switch (step(syntax, pattern, value)) {
            .matched => continue,
            .any_run => {
                retry = .{ .pattern_index = pattern.index, .value_index = value.index };
                continue;
            },
            .mismatched => {},
        }
        const place = if (retry) |*place| place else return false;
        value.index = place.value_index;
        if (value.next() == null) return false;
        place.value_index = value.index;
        pattern.index = place.pattern_index;
    }
}

const Step = enum { matched, mismatched, any_run };

/// Compares the next part of the pattern, which must not be at its end, with the next character of
/// the value.
fn step(syntax: Syntax, pattern: *Reader, value: *Reader) Step {
    var wanted = pattern.next().?;
    if (wanted == syntax.any_run) return .any_run;
    if (wanted == syntax.any_one) return if (value.next() == null) .mismatched else .matched;
    if (wanted == syntax.set) {
        const actual = value.next() orelse return .mismatched;
        return if (setContains(pattern, actual)) .matched else .mismatched;
    }
    if (wanted == syntax.escape) wanted = pattern.next() orelse return .mismatched;
    const actual = value.next() orelse return .mismatched;
    if (wanted == actual) return .matched;
    return if (syntax.ignore_case and lower(wanted) == lower(actual)) .matched else .mismatched;
}

/// Lowers ASCII letters only.
fn lower(character: u32) u32 {
    return switch (character) {
        'A'...'Z' => character + ('a' - 'A'),
        else => character,
    };
}

/// Reads a set up to its `]`. `pattern` is right after the `[`. A set without a `]` contains
/// nothing, even if it starts with `^`.
fn setContains(pattern: *Reader, actual: u32) bool {
    var found = false;
    var member = pattern.next();
    const inverted = member == '^';
    if (inverted) member = pattern.next();
    // At the start, `]` is a member.
    if (member == ']') {
        found = actual == ']';
        member = pattern.next();
    }
    // The start of a range, if a `-` comes next.
    var previous: ?u32 = null;
    while (member) |character| : (member = pattern.next()) {
        if (character == ']') return found != inverted;
        // At the end, `-` is a member.
        const is_range = character == '-' and previous != null and pattern.peek() != null and pattern.peek() != ']';
        if (is_range) {
            const last = pattern.next().?;
            if (previous.? <= actual and actual <= last) found = true;
            previous = null;
        } else {
            if (character == actual) found = true;
            previous = character;
        }
    }
    return false;
}

fn text(bytes: []const u8) Value {
    return .{ .text = bytes };
}

fn expectLike(expected: (Error || Allocator.Error)!?bool, value: Value, pattern: Value, escape: ?Value) !void {
    errdefer std.debug.print("{any} LIKE {any} ESCAPE {any}\n", .{ value, pattern, escape });
    try testing.expectEqual(expected, like(testing.allocator, .utf8, value, pattern, escape));
}

fn expectGlob(expected: ?bool, value: []const u8, pattern: []const u8) !void {
    errdefer std.debug.print("'{s}' GLOB '{s}'\n", .{ value, pattern });
    try testing.expectEqual(expected, try glob(testing.allocator, .utf8, text(value), text(pattern)));
}

test "like: LIKE ignores the case of ASCII letters only" {
    try expectLike(true, text("aBc"), text("AbC"), null);
    try expectLike(false, text("é"), text("É"), null);
    try expectLike(true, text("é"), text("_"), null);
    // The characters next to the letters.
    try expectLike(false, text("@[`{"), text("`{@["), null);
}

test "like: bytes that are not valid UTF-8 are characters too" {
    try expectLike(true, text("\xc3\xa9\xa9"), text("_"), null);
    try expectLike(true, text("\x80\x80"), text("__"), null);
    try expectLike(true, text("\xfe\x85\xa1"), text("\u{161}"), null);
    try expectLike(true, text("\xc1\xa1\xed\xa0\x80"), text("\u{fffd}\u{fffd}"), null);
    try expectLike(false, text("\u{ffff}"), text("\u{fffd}"), null);
}

test "like: values that are not text are compared as text" {
    try expectLike(true, .{ .integer = 10 }, text("1%"), null);
    try expectLike(true, .{ .real = 1 }, text("1.0"), null);
    try expectLike(true, .{ .blob = "a" }, text("a"), null);
    try expectLike(null, .null, text("a"), null);
    try expectLike(null, text("a"), .null, null);
    try expectLike(null, text("a"), text("a"), .null);
}

test "like: NaN counts as NULL" {
    const nan: Value = .{ .real = std.math.nan(f64) };
    try expectLike(null, nan, text("a"), null);
    try expectLike(null, text("a"), nan, null);
    try expectLike(null, text("a"), text("a"), nan);
    try testing.expectEqual(null, try glob(testing.allocator, .utf8, nan, text("a")));
    try testing.expectEqual(null, try glob(testing.allocator, .utf8, text("a"), nan));
}

test "like: text ends at a NUL" {
    try expectLike(false, text("a\x00b"), text("a%b"), null);
    try expectLike(true, text("a\x00b"), text("a"), null);
    try expectLike(true, text("a"), text("a\x00b"), null);
}

test "like: the escape takes away the meaning of the next character" {
    try expectLike(true, text("a%"), text("a\\%"), text("\\"));
    try expectLike(false, text("ab"), text("a\\%"), text("\\"));
    try expectLike(true, text("xx_"), text("%\\_"), text("\\"));
    try expectLike(false, text("a\\"), text("a\\"), text("\\"));
    // A wildcard can be the escape.
    try expectLike(false, text("a"), text("a%"), text("%"));
    try expectLike(true, text("a%"), text("a%%"), text("%"));
    try expectLike(true, text("a_c"), text("%__c"), text("_"));
    // The escape does not ignore case.
    try expectLike(true, text("xa"), text("Xa"), text("x"));
}

test "like: a bad escape or a long pattern is refused before NULL is looked at" {
    for ([_][]const u8{ "", "xx", "\x00", "éé" }) |escape| {
        try expectLike(error.InvalidEscape, text("a"), text("a"), text(escape));
        try expectLike(error.InvalidEscape, .null, .null, text(escape));
    }
    const long: [max_pattern_len + 1]u8 = @splat('%');
    try expectLike(true, text("a"), text(long[1..]), null);
    try expectLike(error.PatternTooLong, .null, text(&long), .null);
    try expectLike(error.PatternTooLong, text("a"), .{ .blob = &@as([max_pattern_len + 1]u8, @splat(0)) }, text("xx"));
    try testing.expectError(error.PatternTooLong, glob(testing.allocator, .utf8, .null, text(&long)));
}

test "like: GLOB wildcards and sets" {
    try expectGlob(true, "abc", "a*");
    try expectGlob(true, "abc", "?b?");
    try expectGlob(false, "abc", "A*");
    try expectGlob(false, "abc", "a[^b]c");
    try expectGlob(true, "a]c", "a[]]c");
    try expectGlob(true, "abc", "a[^]]c");
    try expectGlob(true, "xxb", "*[a-c]");
    try expectGlob(true, "-", "[a-]");
    // After a range, `-` is a member, and it can start another range.
    try expectGlob(true, "-", "[a-c-e]");
    try expectGlob(false, "d", "[a-c-e]");
    // A set without an end.
    try expectGlob(false, "abc", "*[");
    try expectGlob(false, "a", "[^b");
    try expectGlob(false, "a", "[a-");
}

test "like: UTF-16 text and blobs are read in the encoding of the database" {
    const gpa = testing.allocator;
    try testing.expectEqual(true, try like(gpa, .utf16le, .{ .blob = "a\x00" }, text("A\x00"), null));
    try testing.expectEqual(true, try glob(gpa, .utf16be, text("\x00a\x00b"), text("\x00*\x00b")));
    // The limit counts the bytes of a blob as it is, but the bytes of a text in UTF-8.
    const long = try repeat(gpa, "", "a\x00", max_pattern_len / 2 + 1, "");
    defer gpa.free(long);
    try testing.expectEqual(false, try like(gpa, .utf16le, text("a\x00"), text(long), null));
    try testing.expectError(error.PatternTooLong, like(gpa, .utf16le, text("a\x00"), .{ .blob = long }, null));
}

/// Matches `pattern` against `value`, and checks that the bytes read stay in proportion to the
/// product of the two lengths.
fn expectProportional(expected: bool, syntax: Syntax, pattern: []const u8, value: []const u8) !void {
    var pattern_reader: Reader = .init(pattern);
    var value_reader: Reader = .init(value);
    const answer = matches(syntax, &pattern_reader, &value_reader);
    const work = pattern_reader.work + value_reader.work;
    errdefer std.debug.print("{d} bytes against {d} bytes read {d}\n", .{ pattern.len, value.len, work });
    try testing.expectEqual(expected, answer);
    try testing.expect(work <= 4 * (pattern.len + 1) * (value.len + 1));
}

test "like: crafted patterns take work in proportion to the product of the lengths" {
    const gpa = testing.allocator;
    const like_syntax: Syntax = .{ .any_run = '%', .any_one = '_', .ignore_case = true };
    const glob_syntax: Syntax = .{ .any_run = '*', .any_one = '?', .set = '[' };
    for ([_]struct { syntax: Syntax, unit: []const u8, value: []const u8 }{
        .{ .syntax = like_syntax, .unit = "%a", .value = "a" },
        .{ .syntax = like_syntax, .unit = "%", .value = "a" },
        .{ .syntax = like_syntax, .unit = "%_", .value = "a" },
        .{ .syntax = like_syntax, .unit = "a", .value = "a" },
        .{ .syntax = like_syntax, .unit = "%é", .value = "é" },
        .{ .syntax = like_syntax, .unit = "%\xff\x80\x80\x80\x80\x80\x80", .value = "\xff\x80\x80\x80\x80\x80\x80" },
        .{ .syntax = glob_syntax, .unit = "*a", .value = "a" },
        .{ .syntax = glob_syntax, .unit = "*[a]", .value = "a" },
        .{ .syntax = glob_syntax, .unit = "*[^b-z]?", .value = "a" },
        .{ .syntax = glob_syntax, .unit = "*[", .value = "a" },
    }) |case| {
        // The short values come first, so that a matcher that tries every combination fails here
        // instead of never finishing.
        for ([_]usize{ 20, 100, 4000 }) |value_count| {
            for ([_]usize{ 1, 10, 60 }) |pattern_count| {
                const value = try repeat(gpa, "", case.value, value_count, "");
                defer gpa.free(value);
                // Nothing in the value matches the last character, so every way to match is tried.
                const wildcard: []const u8 = if (case.syntax.set == null) "%" else "*";
                const pattern = try repeat(gpa, wildcard, case.unit, pattern_count, "!");
                defer gpa.free(pattern);
                errdefer std.debug.print("pattern: {s}\n", .{pattern});
                try expectProportional(false, case.syntax, pattern, value);
            }
        }
    }
    // The same kind of pattern when it does match.
    const value = try repeat(gpa, "", "a", 4000, "!");
    defer gpa.free(value);
    const pattern = try repeat(gpa, "", "%a", 60, "%!");
    defer gpa.free(pattern);
    try expectProportional(true, like_syntax, pattern, value);
}

fn repeat(gpa: Allocator, head: []const u8, unit: []const u8, count: usize, tail: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, head);
    for (0..count) |_| try out.appendSlice(gpa, unit);
    try out.appendSlice(gpa, tail);
    return out.toOwnedSlice(gpa);
}

test "like: running out of memory is reported without a leak" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator) !void {
            _ = try like(gpa, .utf16le, .{ .real = 1.5 }, text("1\x00%\x00"), text("\\\x00"));
            _ = try glob(gpa, .utf16be, .{ .integer = 15 }, text("\x001\x00*"));
        }
    }.run, .{});
}
