//! The functions of SQL that work on the values of one row, with the answers of sqlite3 3.55.
//!
//! All text is UTF-8, and blobs are read as UTF-8 where a function needs text. Nothing is checked
//! for being valid UTF-8. NaN counts as NULL, because sqlite3 stores it so.
//!
//! sqlite3 does not treat a NUL in the same way everywhere. `length`, `substr`, `quote`, and the
//! characters to trim end at the first one. The other functions of text take it as a character like
//! any other.

const std = @import("std");
const Allocator = std.mem.Allocator;
const aggregate = @import("aggregate.zig");
const Value = @import("record.zig").Value;
const compare = @import("compare.zig");
const Collation = compare.Collation;
const isNull = compare.isNull;
const convert = @import("convert.zig");
const real_text = @import("real_text.zig");
const testing = std.testing;

/// The longest text or blob that sqlite3 makes, in bytes, unless it was built with another limit.
pub const max_length = 1_000_000_000;

/// The most arguments that sqlite3 takes in one call, unless it was built with another limit.
pub const max_argument_count = 1000;

/// The reasons to refuse a call before its arguments are known.
pub const FindError = error{
    /// There is no function with this name. `isMissing` tells whether sqlite3 has one.
    UnknownFunction,
    /// There is a function with this name, but it does not take this many arguments. `min` and `max`
    /// of one argument are aggregate functions, which are not here, and `count`, `sum`, `total`, and `avg`
    /// always are. `resolve.isAggregate` knows them.
    WrongArgumentCount,
};

/// The errors of calling a function.
pub const CallError = Allocator.Error || error{
    /// The result would be longer than `max_length`. sqlite3 also counts a few bytes that it needs
    /// while it makes the result, so some functions refuse a result that is a little shorter.
    TooBig,
    /// The result would be an integer that does not fit in 64 bits.
    IntegerOverflow,
};

/// A function that SQL can call by name.
pub const Function = struct {
    /// In lower case.
    name: []const u8,
    min_arguments: usize,
    max_arguments: usize,
    run: Run,

    /// What the function needs besides its arguments.
    pub const Run = union(enum) {
        plain: *const fn (arena: Allocator, arguments: []const Value) CallError!Value,
        /// Compares its arguments, so it needs a collation. The result is one of the arguments or NULL.
        comparing: *const fn (arguments: []const Value, collation: Collation) Value,
        /// Gives the first argument that is not NULL. sqlite3 does not compute the ones after it, so
        /// a caller that computes the arguments must stop there too.
        first_not_null,
    };

    /// Calls the function. The number of arguments must be one that `find` accepts. `collation`
    /// matters only if the function compares its arguments. The result points into `arguments`,
    /// `arena`, or static memory.
    pub fn call(self: Function, arena: Allocator, arguments: []const Value, collation: Collation) CallError!Value {
        std.debug.assert(self.takes(arguments.len));
        return switch (self.run) {
            .plain => |run| run(arena, arguments),
            .comparing => |run| run(arguments, collation),
            .first_not_null => for (arguments) |argument| {
                if (!isNull(argument)) break argument;
            } else .null,
        };
    }

    fn takes(self: Function, argument_count: usize) bool {
        return argument_count >= self.min_arguments and argument_count <= self.max_arguments;
    }
};

/// Every function. No two have the same name.
pub const table = [_]Function{
    .{ .name = "length", .min_arguments = 1, .max_arguments = 1, .run = .{ .plain = length } },
    .{ .name = "substr", .min_arguments = 2, .max_arguments = 3, .run = .{ .plain = substr } },
    .{ .name = "upper", .min_arguments = 1, .max_arguments = 1, .run = .{ .plain = MapBytes(std.ascii.toUpper).run } },
    .{ .name = "lower", .min_arguments = 1, .max_arguments = 1, .run = .{ .plain = MapBytes(std.ascii.toLower).run } },
    .{ .name = "trim", .min_arguments = 1, .max_arguments = 2, .run = .{ .plain = Trim(.{ .start = true, .end = true }).run } },
    .{ .name = "ltrim", .min_arguments = 1, .max_arguments = 2, .run = .{ .plain = Trim(.{ .start = true, .end = false }).run } },
    .{ .name = "rtrim", .min_arguments = 1, .max_arguments = 2, .run = .{ .plain = Trim(.{ .start = false, .end = true }).run } },
    .{ .name = "replace", .min_arguments = 3, .max_arguments = 3, .run = .{ .plain = replace } },
    .{ .name = "instr", .min_arguments = 2, .max_arguments = 2, .run = .{ .plain = instr } },
    .{ .name = "hex", .min_arguments = 1, .max_arguments = 1, .run = .{ .plain = hex } },
    .{ .name = "quote", .min_arguments = 1, .max_arguments = 1, .run = .{ .plain = quote } },
    .{ .name = "abs", .min_arguments = 1, .max_arguments = 1, .run = .{ .plain = abs } },
    .{ .name = "round", .min_arguments = 1, .max_arguments = 2, .run = .{ .plain = round } },
    .{ .name = "typeof", .min_arguments = 1, .max_arguments = 1, .run = .{ .plain = typeOf } },
    .{ .name = "coalesce", .min_arguments = 2, .max_arguments = max_argument_count, .run = .first_not_null },
    .{ .name = "ifnull", .min_arguments = 2, .max_arguments = 2, .run = .first_not_null },
    .{ .name = "nullif", .min_arguments = 2, .max_arguments = 2, .run = .{ .comparing = nullIf } },
    .{ .name = "min", .min_arguments = 2, .max_arguments = max_argument_count, .run = .{ .comparing = smallest } },
    .{ .name = "max", .min_arguments = 2, .max_arguments = max_argument_count, .run = .{ .comparing = largest } },
};

/// The functions that sqlite3 3.55 has, and neither `table` nor `aggregate.Function` does, in lower case. Some builds of
/// sqlite3 do not have all of them.
const missing_names = [_][]const u8{
    // zig fmt: off
    "acos", "acosh", "asin", "asinh", "atan", "atan2", "atanh", "ceil", "ceiling", "changes",
    "char", "concat", "concat_ws", "cos", "cosh", "cume_dist", "current_date",
    "current_time", "current_timestamp", "date", "datetime", "degrees", "dense_rank", "exp",
    "first_value", "floor", "format", "glob", "group_concat", "if", "iif", "json",
    "json_array", "json_array_insert", "json_array_length", "json_error_position", "json_extract",
    "json_group_array", "json_group_object", "json_insert", "json_object", "json_patch",
    "json_pretty", "json_quote", "json_remove", "json_replace", "json_set", "json_type",
    "json_valid", "jsonb", "jsonb_array", "jsonb_array_insert", "jsonb_extract",
    "jsonb_group_array", "jsonb_group_object", "jsonb_insert", "jsonb_object", "jsonb_patch",
    "jsonb_remove", "jsonb_replace", "jsonb_set", "julianday", "lag", "last_insert_rowid",
    "last_value", "lead", "like", "likelihood", "likely", "ln", "load_extension", "log", "log10",
    "log2", "median", "mod", "nth_value", "ntile", "octet_length",
    "percent_rank", "percentile", "percentile_cont", "percentile_disc", "pi", "pow", "power",
    "printf", "radians", "random", "randomblob", "rank", "row_number", "sign", "sin", "sinh",
    "soundex", "sqlite_compileoption_get", "sqlite_compileoption_used", "sqlite_log",
    "sqlite_offset", "sqlite_source_id", "sqlite_version", "sqrt", "strftime", "string_agg",
    "substring", "subtype", "tan", "tanh", "time", "timediff", "total_changes",
    "trunc", "unhex", "unicode", "unistr", "unistr_quote", "unixepoch", "unlikely", "zeroblob",
    // zig fmt: on
};

/// Whether sqlite3 has a function with this name that cannot be called here yet. The case of ASCII
/// letters in `name` does not matter.
pub fn isMissing(name: []const u8) bool {
    for (&missing_names) |other| if (std.ascii.eqlIgnoreCase(name, other)) return true;
    return false;
}

/// Finds the function that a call with `argument_count` arguments means. The case of ASCII letters
/// in `name` does not matter.
pub fn find(name: []const u8, argument_count: usize) FindError!*const Function {
    for (&table) |*function| {
        if (!std.ascii.eqlIgnoreCase(name, function.name)) continue;
        return if (function.takes(argument_count)) function else error.WrongArgumentCount;
    }
    return if (aggregate.Function.find(name) != null) error.WrongArgumentCount else error.UnknownFunction;
}

/// Counts the characters of text, and the bytes of a blob.
fn length(arena: Allocator, arguments: []const Value) CallError!Value {
    const bytes = try textOf(arena, arguments[0]) orelse return .null;
    return .{ .integer = @intCast(if (arguments[0] == .blob) bytes.len else characterCount(untilNul(bytes), .together)) };
}

/// Takes a part of a text by characters, or of a blob by bytes.
fn substr(arena: Allocator, arguments: []const Value) CallError!Value {
    const start = try integerOf(arena, arguments[1]) orelse return .null;
    const count = if (arguments.len == 3) try integerOf(arena, arguments[2]) orelse return .null else null;
    const is_blob = arguments[0] == .blob;
    const all = try textOf(arena, arguments[0]) orelse return .null;
    const bytes = if (is_blob) all else untilNul(all);

    // The arguments can be near the limits of 64 bits, so calculate with more.
    // sqlite3 counts the length in another way than it finds the place, which shows if the text is not UTF-8.
    const len: i128 = if (is_blob) bytes.len else characterCount(bytes, .apart);
    // Counted from 0. A start of 0 means the place before the first character.
    const place: i128 = if (start < 0) len + start else @as(i128, start) - 1;
    const other = if (count) |given| place + given else len;
    // A negative count takes what comes before the start. Without a count, a start past the end takes nothing.
    const from: usize = @intCast(std.math.clamp(if (count == null) place else @min(place, other), 0, len));
    const to: usize = @intCast(std.math.clamp(@max(place, other), 0, len));
    if (is_blob) return .{ .blob = bytes[from..to] };
    const rest = bytes[characterOffset(bytes, from)..];
    return .{ .text = rest[0..characterOffset(rest, to - from)] };
}

/// Changes the text byte by byte.
fn MapBytes(comptime map: fn (u8) u8) type {
    return struct {
        fn run(arena: Allocator, arguments: []const Value) CallError!Value {
            const text = try textOf(arena, arguments[0]) orelse return .null;
            const out = try arena.alloc(u8, text.len);
            for (out, text) |*to, from| to.* = map(from);
            return .{ .text = out };
        }
    };
}

/// Removes the characters of the second argument from the ends of the first. Without a second
/// argument, removes only spaces, and no other white space.
fn Trim(comptime ends: struct { start: bool, end: bool }) type {
    return struct {
        fn run(arena: Allocator, arguments: []const Value) CallError!Value {
            var text = try textOf(arena, arguments[0]) orelse return .null;
            const set = if (arguments.len == 2) untilNul(try textOf(arena, arguments[1]) orelse return .null) else " ";
            if (ends.start) while (matchInSet(text, set, std.mem.startsWith)) |len| {
                text = text[len..];
            };
            if (ends.end) while (matchInSet(text, set, std.mem.endsWith)) |len| {
                text = text[0 .. text.len - len];
            };
            return .{ .text = text };
        }
    };
}

/// The length of the first character in `set` that `text` has at the end that `matches` looks at.
/// Returns null if there is none.
fn matchInSet(text: []const u8, set: []const u8, comptime matches: fn (type, []const u8, []const u8) bool) ?usize {
    var rest = set;
    while (rest.len > 0) {
        const len = characterLen(rest, .apart);
        if (matches(u8, text, rest[0..len])) return len;
        rest = rest[len..];
    }
    return null;
}

/// Replaces every occurrence of the second argument, from left to right and without overlaps.
fn replace(arena: Allocator, arguments: []const Value) CallError!Value {
    const text = try textOf(arena, arguments[0]) orelse return .null;
    const pattern = try textOf(arena, arguments[1]) orelse return .null;
    // sqlite3 also takes a pattern that starts with a NUL as empty. It looks at the replacement only
    // after this, so NULL does not matter here.
    if (untilNul(pattern).len == 0) return .{ .text = text };
    const replacement = try textOf(arena, arguments[2]) orelse return .null;

    const count: u64 = std.mem.count(u8, text, pattern);
    if (count == 0) return .{ .text = text };
    const len = (text.len - count * pattern.len) +| count *| replacement.len;
    if (len > max_length) return error.TooBig;
    const out = try arena.alloc(u8, @intCast(len));
    _ = std.mem.replace(u8, text, pattern, replacement, out);
    return .{ .text = out };
}

/// Finds the first occurrence of the second argument. Counts from 1, and gives 0 if there is none.
/// Counts bytes if both are blobs, and characters otherwise.
fn instr(arena: Allocator, arguments: []const Value) CallError!Value {
    const by_bytes = arguments[0] == .blob and arguments[1] == .blob;
    var rest = try textOf(arena, arguments[0]) orelse return .null;
    const wanted = try textOf(arena, arguments[1]) orelse return .null;
    var place: i64 = 1;
    while (rest.len >= wanted.len) : (place += 1) {
        if (std.mem.startsWith(u8, rest, wanted)) return .{ .integer = place };
        rest = rest[1..];
        // Unlike in `characterLen`, these bytes belong to the one before them even if that is ASCII.
        if (!by_bytes) while (rest.len > 0 and isContinuation(rest[0])) {
            rest = rest[1..];
        };
    }
    return .{ .integer = 0 };
}

/// Writes the bytes of the argument as hexadecimal digits. For a number, those are the bytes of its
/// text. NULL gives an empty text.
fn hex(arena: Allocator, arguments: []const Value) CallError!Value {
    const bytes = try textOf(arena, arguments[0]) orelse "";
    if (@as(u64, bytes.len) * 2 + 1 > max_length) return error.TooBig;
    const out = try arena.alloc(u8, bytes.len * 2);
    writeHex(out, bytes);
    return .{ .text = out };
}

/// Writes the argument as SQL. NULL gives the text `NULL`. What follows a NUL in a text is lost.
fn quote(arena: Allocator, arguments: []const Value) CallError!Value {
    const value = arguments[0];
    switch (value) {
        .null => return .{ .text = "NULL" },
        .integer => return .{ .text = try convert.numberText(arena, value) },
        .real => |real| {
            if (std.math.isNan(real)) return .{ .text = "NULL" };
            // SQL has no word for infinity, but reads a number that is too large as it.
            if (std.math.isInf(real)) return .{ .text = if (real < 0) "-9.0e+999" else "9.0e+999" };
            return .{ .text = try convert.numberText(arena, value) };
        },
        .text => |bytes| {
            const text = untilNul(bytes);
            const len = @as(u64, text.len) + std.mem.countScalar(u8, text, '\'') + 2;
            if (len + 1 > max_length) return error.TooBig;
            const out = try arena.alloc(u8, @intCast(len));
            out[0] = '\'';
            _ = std.mem.replace(u8, text, "'", "''", out[1..]);
            out[out.len - 1] = '\'';
            return .{ .text = out };
        },
        .blob => |bytes| {
            if (@as(u64, bytes.len) * 2 + 5 > max_length) return error.TooBig;
            const out = try arena.alloc(u8, bytes.len * 2 + 3);
            out[0..2].* = "X'".*;
            writeHex(out[2 .. out.len - 1], bytes);
            out[out.len - 1] = '\'';
            return .{ .text = out };
        },
    }
}

/// `out` must be twice as long as `bytes`.
fn writeHex(out: []u8, bytes: []const u8) void {
    for (bytes, 0..) |byte, i| out[i * 2 ..][0..2].* = std.fmt.hex(byte);
    for (out) |*digit| digit.* = std.ascii.toUpper(digit.*);
}

/// Removes the sign. Text and blobs always give a real number, even if they hold an integer.
fn abs(arena: Allocator, arguments: []const Value) CallError!Value {
    if (arguments[0] == .integer) {
        const magnitude = @abs(arguments[0].integer);
        return .{ .integer = std.math.cast(i64, magnitude) orelse return error.IntegerOverflow };
    }
    return .{ .real = @abs(try realOf(arena, arguments[0]) orelse return .null) };
}

/// Rounds to the number of decimal places in the second argument, or to none without it. Always
/// gives a real number.
fn round(arena: Allocator, arguments: []const Value) CallError!Value {
    const places = if (arguments.len == 2) try integerOf(arena, arguments[1]) orelse return .null else 0;
    const real = try realOf(arena, arguments[0]) orelse return .null;
    // sqlite3 has these limits too.
    return .{ .real = real_text.round(real, @intCast(std.math.clamp(places, 0, 30))) };
}

/// Names the type of the argument.
fn typeOf(_: Allocator, arguments: []const Value) CallError!Value {
    const is_nan = arguments[0] == .real and std.math.isNan(arguments[0].real);
    return .{ .text = if (is_nan) "null" else @tagName(arguments[0]) };
}

/// Gives NULL if the arguments are equal, and the first one otherwise. They are not converted, so a
/// number is never equal to a text.
fn nullIf(arguments: []const Value, collation: Collation) Value {
    return if (compare.order(arguments[0], arguments[1], collation) == .eq) .null else arguments[0];
}

/// The smallest argument, or NULL if there is a NULL. Of equal ones, sqlite3 gives the last.
fn smallest(arguments: []const Value, collation: Collation) Value {
    var best = arguments[0];
    for (arguments) |argument| {
        if (isNull(argument)) return .null;
        if (compare.order(argument, best, collation) != .gt) best = argument;
    }
    return best;
}

/// The largest argument, or NULL if there is a NULL. Of equal ones, sqlite3 gives the first.
fn largest(arguments: []const Value, collation: Collation) Value {
    var best = arguments[0];
    for (arguments) |argument| {
        if (isNull(argument)) return .null;
        if (compare.order(argument, best, collation) == .gt) best = argument;
    }
    return best;
}

/// The bytes of text and blobs, and the text of numbers. Returns null for NULL.
fn textOf(arena: Allocator, value: Value) Allocator.Error!?[]const u8 {
    return switch (try convert.cast(arena, value, .text)) {
        .null => null,
        .text => |text| text,
        .integer, .real, .blob => unreachable,
    };
}

/// The integer that `CAST` gives. Returns null for NULL.
fn integerOf(arena: Allocator, value: Value) Allocator.Error!?i64 {
    return switch (try convert.cast(arena, value, .integer)) {
        .null => null,
        .integer => |integer| integer,
        .real, .text, .blob => unreachable,
    };
}

/// The real number that `CAST` gives. Returns null for NULL.
fn realOf(arena: Allocator, value: Value) Allocator.Error!?f64 {
    return switch (try convert.cast(arena, value, .real)) {
        .null => null,
        .real => |real| real,
        .integer, .text, .blob => unreachable,
    };
}

fn untilNul(text: []const u8) []const u8 {
    return text[0 .. std.mem.findScalar(u8, text, 0) orelse text.len];
}

/// How to count continuation bytes that have no byte from 0xC0 on before them. sqlite3 does not do
/// it in the same way everywhere. Valid UTF-8 has none.
const Strays = enum {
    /// Each is a character.
    apart,
    /// All that follow each other are one character.
    together,
};

/// The length in bytes of the first character. As in sqlite3, a byte from 0xC0 on takes all the
/// continuation bytes after it, however many there are.
fn characterLen(text: []const u8, strays: Strays) usize {
    const lowest: u8 = switch (strays) {
        .apart => 0xc0,
        .together => 0x80,
    };
    var len: usize = 1;
    if (text[0] >= lowest) {
        while (len < text.len and isContinuation(text[len])) len += 1;
    }
    return len;
}

fn isContinuation(byte: u8) bool {
    return byte & 0xc0 == 0x80;
}

fn characterCount(text: []const u8, strays: Strays) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (count += 1) i += characterLen(text[i..], strays);
    return count;
}

/// Where the character with number `index` starts, counted from 0. Gives the end of `text` if it
/// has no more than `index` characters.
fn characterOffset(text: []const u8, index: usize) usize {
    var offset: usize = 0;
    for (0..index) |_| {
        if (offset == text.len) break;
        offset += characterLen(text[offset..], .together);
    }
    return offset;
}

const min_integer: Value = .{ .integer = std.math.minInt(i64) };
const max_integer: Value = .{ .integer = std.math.maxInt(i64) };

fn expectCall(expected: Value, name: []const u8, arguments: []const Value) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    errdefer std.debug.print("{s} of {any}\n", .{ name, arguments });
    const function = try find(name, arguments.len);
    try testing.expectEqualDeep(expected, try function.call(arena.allocator(), arguments, .binary));
}

test "functions: a name is found in any case, and only with the right number of arguments" {
    for ([_]struct { []const u8, usize, usize }{
        .{ "length", 1, 1 },
        .{ "SUBSTR", 2, 3 },
        .{ "Upper", 1, 1 },
        .{ "lower", 1, 1 },
        .{ "trim", 1, 2 },
        .{ "lTrim", 1, 2 },
        .{ "rtrim", 1, 2 },
        .{ "REPLACE", 3, 3 },
        .{ "instr", 2, 2 },
    }) |case| {
        const name, const min, const max = case;
        for (0..6) |count| {
            errdefer std.debug.print("{s} with {d} arguments\n", .{ name, count });
            if (count < min or count > max) {
                try testing.expectError(error.WrongArgumentCount, find(name, count));
            } else {
                try testing.expect(std.ascii.eqlIgnoreCase(name, (try find(name, count)).name));
            }
        }
    }
    for ([_][]const u8{ "", "nope", "length ", " length", "lengt", "length\x00", "lengthé" }) |name| {
        for (0..4) |count| try testing.expectError(error.UnknownFunction, find(name, count));
    }
}

test "functions: a function that only sqlite3 has is missing, and no other one is" {
    for ([_][]const u8{ "iif", "CHAR", "Sqrt" }) |name| try testing.expect(isMissing(name));
    for ([_][]const u8{ "", "nope", "sqr", "sqrt " }) |name| try testing.expect(!isMissing(name));
    for (&table) |*function| try testing.expect(!isMissing(function.name));
}

test "functions: length counts characters up to a NUL, and the bytes of a blob" {
    for ([_]struct { Value, i64 }{
        .{ .{ .text = "" }, 0 },
        .{ .{ .text = "aé\u{1f600}" }, 3 },
        .{ .{ .text = "a\x00b" }, 1 },
        .{ .{ .text = "\xf0\x90\x80\x80\x80\x80" }, 1 },
        .{ .{ .text = "\x80\x80a\x80" }, 3 },
        .{ .{ .text = "\xc3" }, 1 },
        .{ .{ .blob = "a\x00é" }, 4 },
        .{ .{ .integer = -12 }, 3 },
        .{ .{ .real = 12.5 }, 4 },
    }) |case| try expectCall(.{ .integer = case[1] }, "length", &.{case[0]});
}

test "functions: substr counts from either end and in either direction" {
    const Case = struct { Value, ?Value, []const u8 };
    for ([_]Case{
        .{ .{ .integer = 2 }, null, "ello" },
        .{ .{ .integer = 0 }, null, "hello" },
        .{ .{ .integer = 6 }, null, "" },
        .{ .{ .integer = -2 }, null, "lo" },
        .{ .{ .integer = -9 }, null, "hello" },
        .{ min_integer, null, "hello" },
        .{ max_integer, null, "" },
        .{ .{ .integer = 0 }, .{ .integer = 2 }, "h" },
        .{ .{ .integer = 0 }, .{ .integer = -2 }, "" },
        .{ .{ .integer = -2 }, .{ .integer = -2 }, "el" },
        .{ .{ .integer = 2 }, .{ .integer = -5 }, "h" },
        .{ .{ .integer = -7 }, .{ .integer = 3 }, "h" },
        .{ .{ .integer = 8 }, .{ .integer = -4 }, "lo" },
        .{ .{ .integer = 3 }, .{ .integer = 0 }, "" },
        .{ min_integer, max_integer, "hell" },
        .{ min_integer, min_integer, "" },
        .{ max_integer, max_integer, "" },
        .{ max_integer, min_integer, "hello" },
        .{ .{ .text = "2abc" }, .{ .real = 2.9 }, "el" },
    }) |case| {
        const start, const count, const expected = case;
        for ([_]Value{ .{ .text = "hello" }, .{ .blob = "hello" } }) |value| {
            const result: Value = if (value == .blob) .{ .blob = expected } else .{ .text = expected };
            if (count) |given| {
                try expectCall(result, "substr", &.{ value, start, given });
            } else {
                try expectCall(result, "substr", &.{ value, start });
            }
        }
    }
    const two: Value = .{ .integer = 2 };
    try expectCall(.{ .text = "é\u{1f600}" }, "substr", &.{ .{ .text = "aé\u{1f600}b" }, two, two });
    try expectCall(.{ .blob = "\xc3\xa9" }, "substr", &.{ .{ .blob = "aé\u{1f600}b" }, two, two });
    try expectCall(.{ .text = "a" }, "substr", &.{ .{ .text = "a\x00b" }, .{ .integer = -1 } });
    // From the start, the two bytes are one character. For the length, they are two.
    try expectCall(.{ .text = "\x80\x80" }, "substr", &.{ .{ .text = "\x80\x80a" }, .{ .integer = 1 }, .{ .integer = 1 } });
    try expectCall(.{ .text = "" }, "substr", &.{ .{ .text = "\x80\x80a" }, .{ .integer = -1 } });
    try expectCall(.{ .text = "23" }, "substr", &.{ .{ .integer = 12345 }, two, two });
    try expectCall(.{ .blob = "" }, "substr", &.{ .{ .blob = "" }, .{ .integer = 1 } });
}

test "functions: upper and lower change only ASCII letters" {
    try expectCall(.{ .text = "AéZ\x00B{" }, "upper", &.{.{ .text = "aéz\x00b{" }});
    try expectCall(.{ .text = "aÉz\x00b[" }, "lower", &.{.{ .text = "AÉZ\x00B[" }});
    try expectCall(.{ .text = "AB" }, "upper", &.{.{ .blob = "ab" }});
    try expectCall(.{ .text = "1.0E+100" }, "upper", &.{.{ .real = 1e100 }});
}

test "functions: trim removes whole characters from the ends it is for" {
    const Case = struct { []const u8, ?[]const u8, [3][]const u8 };
    // The answers are for trim, ltrim and rtrim.
    for ([_]Case{
        .{ "  a b  ", null, .{ "a b", "a b  ", "  a b" } },
        .{ "\ta\n", null, .{ "\ta\n", "\ta\n", "\ta\n" } },
        .{ "   ", null, .{ "", "", "" } },
        .{ "abcba", "ab", .{ "c", "cba", "abc" } },
        .{ "éaé", "é", .{ "a", "aé", "éa" } },
        // è starts with the same byte as é.
        .{ "èaè", "é", .{ "èaè", "èaè", "èaè" } },
        .{ "\xa9\x80a", "\x80\xa9", .{ "a", "a", "\xa9\x80a" } },
        .{ " a ", "", .{ " a ", " a ", " a " } },
        // The characters to trim end at a NUL.
        .{ "ba\x00b", "b\x00a", .{ "a\x00", "a\x00b", "ba\x00" } },
    }) |case| {
        const text, const set, const answers = case;
        for ([_][]const u8{ "trim", "ltrim", "rtrim" }, answers) |name, answer| {
            if (set) |given| {
                try expectCall(.{ .text = answer }, name, &.{ .{ .text = text }, .{ .text = given } });
            } else {
                try expectCall(.{ .text = answer }, name, &.{.{ .text = text }});
            }
        }
    }
}

test "functions: replace goes from left to right, and ignores an empty pattern" {
    for ([_][4][]const u8{
        .{ "abcabc", "b", "xy", "axycaxyc" },
        .{ "aaa", "aa", "b", "ba" },
        .{ "aaaa", "a", "", "" },
        .{ "abc", "", "x", "abc" },
        .{ "abc", "z", "x", "abc" },
        .{ "a\x00b", "\x00", "x", "a\x00b" },
        .{ "a\x00b", "a\x00", "x", "xb" },
    }) |case| {
        try expectCall(.{ .text = case[3] }, "replace", &.{ .{ .text = case[0] }, .{ .text = case[1] }, .{ .text = case[2] } });
    }
    try expectCall(.{ .text = "12" }, "replace", &.{ .{ .integer = 12 }, .{ .text = "" }, .null });
}

test "functions: instr counts characters, and bytes only in two blobs" {
    for ([_]struct { []const u8, []const u8, i64, i64 }{
        .{ "hello", "l", 3, 3 },
        .{ "hello", "", 1, 1 },
        .{ "", "", 1, 1 },
        .{ "", "a", 0, 0 },
        .{ "hello", "lox", 0, 0 },
        .{ "éa", "a", 2, 3 },
        .{ "é", "\xa9", 0, 2 },
        .{ "\xa9a", "\xa9", 1, 1 },
        .{ "a\x80\x80b", "b", 2, 4 },
        .{ "a\x00b", "b", 3, 3 },
    }) |case| {
        const text, const wanted, const by_characters, const by_bytes = case;
        try expectCall(.{ .integer = by_characters }, "instr", &.{ .{ .text = text }, .{ .text = wanted } });
        try expectCall(.{ .integer = by_characters }, "instr", &.{ .{ .blob = text }, .{ .text = wanted } });
        try expectCall(.{ .integer = by_characters }, "instr", &.{ .{ .text = text }, .{ .blob = wanted } });
        try expectCall(.{ .integer = by_bytes }, "instr", &.{ .{ .blob = text }, .{ .blob = wanted } });
    }
}

test "functions: a NULL or NaN argument makes the result NULL" {
    for (&table) |*function| {
        // The first three describe their argument, and NULL is as good as any other. The rest are about
        // which argument is NULL. Other tests have their answers.
        const describes = for ([_][]const u8{ "hex", "quote", "typeof", "coalesce", "ifnull", "nullif" }) |name| {
            if (std.mem.eql(u8, function.name, name)) break true;
        } else false;
        if (describes) continue;
        const most: usize = @min(function.max_arguments, 3);
        for (function.min_arguments..most + 1) |count| {
            for (0..count) |place| {
                for ([_]Value{ .null, .{ .real = std.math.nan(f64) } }) |missing| {
                    var arguments: [3]Value = @splat(.{ .text = "1" });
                    arguments[place] = missing;
                    try expectCall(.null, function.name, arguments[0..count]);
                }
            }
        }
    }
}

test "functions: a result over the length limit is refused before it is made" {
    const text: Value = .{ .text = &@as([40_000]u8, @splat('a')) };
    try testing.expectError(error.TooBig, (try find("replace", 3)).call(testing.failing_allocator, &.{ text, .{ .text = "a" }, text }, .binary));
}

test "functions: the functions of numbers and types are found with the right number of arguments" {
    for ([_]struct { []const u8, usize }{
        .{ "HEX", 1 },
        .{ "quote", 1 },
        .{ "Abs", 1 },
        .{ "round", 2 },
        .{ "TypeOf", 1 },
    }) |case| {
        const name, const max = case;
        for (0..4) |count| {
            errdefer std.debug.print("{s} with {d} arguments\n", .{ name, count });
            if (count < 1 or count > max) {
                try testing.expectError(error.WrongArgumentCount, find(name, count));
            } else {
                try testing.expect(std.ascii.eqlIgnoreCase(name, (try find(name, count)).name));
            }
        }
    }
}

test "functions: hex, quote and typeof describe NULL and NaN" {
    for ([_]Value{ .null, .{ .real = std.math.nan(f64) } }) |missing| {
        try expectCall(.{ .text = "" }, "hex", &.{missing});
        try expectCall(.{ .text = "NULL" }, "quote", &.{missing});
        try expectCall(.{ .text = "null" }, "typeof", &.{missing});
    }
}

test "functions: hex writes the bytes of a text or blob, and of the text of a number" {
    try expectCall(.{ .text = "6100C3A9" }, "hex", &.{.{ .text = "a\x00é" }});
    try expectCall(.{ .text = "00FF" }, "hex", &.{.{ .blob = "\x00\xff" }});
    try expectCall(.{ .text = "" }, "hex", &.{.{ .blob = "" }});
    try expectCall(.{ .text = "323535" }, "hex", &.{.{ .integer = 255 }});
    try expectCall(.{ .text = "2D312E35" }, "hex", &.{.{ .real = -1.5 }});
}

test "functions: quote writes a value as SQL" {
    for ([_]struct { Value, []const u8 }{
        .{ min_integer, "-9223372036854775808" },
        .{ .{ .real = 1 }, "1.0" },
        .{ .{ .real = -0.0 }, "0.0" },
        .{ .{ .real = 0.30000000000000004 }, "0.30000000000000004" },
        .{ .{ .real = std.math.inf(f64) }, "9.0e+999" },
        .{ .{ .real = -std.math.inf(f64) }, "-9.0e+999" },
        .{ .{ .text = "" }, "''" },
        .{ .{ .text = "it's é" }, "'it''s é'" },
        .{ .{ .text = "''" }, "''''''" },
        .{ .{ .text = "a\x00'b" }, "'a'" },
        .{ .{ .blob = "" }, "X''" },
        .{ .{ .blob = "\x00\xff'" }, "X'00FF27'" },
    }) |case| try expectCall(.{ .text = case[1] }, "quote", &.{case[0]});
}

test "functions: abs keeps an integer and refuses the smallest one" {
    try expectCall(max_integer, "abs", &.{.{ .integer = -std.math.maxInt(i64) }});
    try expectCall(.{ .integer = 0 }, "abs", &.{.{ .integer = 0 }});
    try expectCall(.{ .real = 1.5 }, "abs", &.{.{ .real = -1.5 }});
    try expectCall(.{ .real = 2 }, "abs", &.{.{ .text = "-2" }});
    try expectCall(.{ .real = 0 }, "abs", &.{.{ .text = "abc" }});
    try expectCall(.{ .real = 2 }, "abs", &.{.{ .blob = " -2x" }});
    try expectCall(.{ .real = 0x1p63 }, "abs", &.{.{ .text = "-9223372036854775808" }});
    try testing.expectError(error.IntegerOverflow, (try find("abs", 1)).call(testing.failing_allocator, &.{min_integer}, .binary));
}

test "functions: round takes from 0 to 30 places and gives a real number" {
    try expectCall(.{ .real = 5 }, "round", &.{.{ .integer = 5 }});
    try expectCall(.{ .real = 3 }, "round", &.{.{ .real = 2.5 }});
    try expectCall(.{ .real = 1.3 }, "round", &.{ .{ .text = "1.25x" }, .{ .blob = "1" } });
    try expectCall(.{ .real = 1.5 }, "round", &.{ .{ .real = 1.5 }, .{ .real = 1.9 } });
    try expectCall(.{ .real = 2 }, "round", &.{ .{ .real = 1.5 }, .{ .integer = -1 } });
    try expectCall(.{ .real = 2 }, "round", &.{ .{ .real = 1.5 }, min_integer });
    try expectCall(.{ .real = 0 }, "round", &.{ .{ .real = 1e-40 }, max_integer });
    try expectCall(.null, "round", &.{ .{ .integer = 1 }, .null });
}

test "functions: typeof names the type" {
    try expectCall(.{ .text = "integer" }, "typeof", &.{.{ .integer = 1 }});
    try expectCall(.{ .text = "real" }, "typeof", &.{.{ .real = 1 }});
    try expectCall(.{ .text = "text" }, "typeof", &.{.{ .text = "1" }});
    try expectCall(.{ .text = "blob" }, "typeof", &.{.{ .blob = "1" }});
}

test "functions: hex and quote refuse a blob whose digits would be over the length limit" {
    // Only the lengths are looked at, never the bytes.
    const start: [*]const u8 = "";
    const refused = [_]struct { []const u8, usize }{ .{ "hex", 500_000_000 }, .{ "quote", 499_999_998 } };
    for (refused) |case| {
        const name, const len = case;
        const function = try find(name, 1);
        try testing.expectError(error.TooBig, function.call(testing.failing_allocator, &.{.{ .blob = start[0..len] }}, .binary));
        // One byte less is accepted, and gets as far as asking for memory.
        try testing.expectError(error.OutOfMemory, function.call(testing.failing_allocator, &.{.{ .blob = start[0 .. len - 1] }}, .binary));
    }
}

test "functions: coalesce, ifnull, nullif, min and max are found with the right number of arguments" {
    for ([_]struct { []const u8, usize }{
        .{ "Coalesce", 1000 },
        .{ "IFNULL", 2 },
        .{ "nullif", 2 },
        .{ "Min", 1000 },
        .{ "max", 1000 },
    }) |case| {
        const name, const most = case;
        for ([_]usize{ 0, 1, 2, 3, 1000, 1001 }) |count| {
            errdefer std.debug.print("{s} with {d} arguments\n", .{ name, count });
            if (count < 2 or count > most) {
                try testing.expectError(error.WrongArgumentCount, find(name, count));
            } else {
                try testing.expect(std.ascii.eqlIgnoreCase(name, (try find(name, count)).name));
            }
        }
    }
}

test "functions: coalesce and ifnull give the first argument that is not NULL" {
    const nan: Value = .{ .real = std.math.nan(f64) };
    const one: Value = .{ .integer = 1 };
    const empty: Value = .{ .text = "" };
    for ([_][]const u8{ "coalesce", "ifnull" }) |name| {
        try expectCall(one, name, &.{ one, empty });
        try expectCall(empty, name, &.{ .null, empty });
        try expectCall(empty, name, &.{ nan, empty });
        try expectCall(.null, name, &.{ .null, .null });
        try expectCall(.null, name, &.{ .null, nan });
    }
    try expectCall(one, "coalesce", &.{ .null, nan, .null, one, empty });
}

fn expectCompared(expected: Value, name: []const u8, arguments: []const Value, collation: Collation) !void {
    errdefer std.debug.print("{s} of {any} with {t}\n", .{ name, arguments, collation });
    const function = try find(name, arguments.len);
    try testing.expectEqualDeep(expected, try function.call(testing.failing_allocator, arguments, collation));
}

test "functions: nullif compares without converting" {
    const one: Value = .{ .integer = 1 };
    try expectCompared(.null, "nullif", &.{ one, .{ .real = 1 } }, .binary);
    try expectCompared(one, "nullif", &.{ one, .{ .text = "1" } }, .binary);
    try expectCompared(one, "nullif", &.{ one, .null }, .binary);
    try expectCompared(.null, "nullif", &.{ .null, one }, .binary);
    try expectCompared(.null, "nullif", &.{ .null, .null }, .binary);
    try expectCompared(.{ .text = "a" }, "nullif", &.{ .{ .text = "a" }, .{ .blob = "a" } }, .binary);
    try expectCompared(.{ .text = "a" }, "nullif", &.{ .{ .text = "a" }, .{ .text = "A" } }, .binary);
    try expectCompared(.null, "nullif", &.{ .{ .text = "a" }, .{ .text = "A" } }, .nocase);
    try expectCompared(.null, "nullif", &.{ .{ .text = "a" }, .{ .text = "a " } }, .rtrim);
}

test "functions: min gives the last of equal arguments, and max the first" {
    const Case = struct { []const Value, Collation, Value, Value };
    const one: Value = .{ .integer = 1 };
    const one_real: Value = .{ .real = 1 };
    const lower: Value = .{ .text = "a" };
    const upper: Value = .{ .text = "A" };
    for ([_]Case{
        // The answers are for min and max.
        .{ &.{ one, one_real }, .binary, one_real, one },
        .{ &.{ one_real, one }, .binary, one, one_real },
        .{ &.{ .{ .integer = 2 }, one, .{ .integer = 3 }, one_real }, .binary, one_real, .{ .integer = 3 } },
        .{ &.{ .{ .integer = 9 }, .{ .text = "1" }, .{ .blob = "" } }, .binary, .{ .integer = 9 }, .{ .blob = "" } },
        .{ &.{ lower, upper }, .binary, upper, lower },
        .{ &.{ lower, upper }, .nocase, upper, lower },
        .{ &.{ upper, lower }, .nocase, lower, upper },
        .{ &.{ lower, .{ .text = "B" } }, .nocase, lower, .{ .text = "B" } },
        .{ &.{ max_integer, .{ .real = 0x1p63 } }, .binary, max_integer, .{ .real = 0x1p63 } },
        .{ &.{ one, .null }, .binary, .null, .null },
        .{ &.{ one, lower, .{ .real = std.math.nan(f64) } }, .binary, .null, .null },
    }) |case| {
        try expectCompared(case[2], "min", case[0], case[1]);
        try expectCompared(case[3], "max", case[0], case[1]);
    }
}
