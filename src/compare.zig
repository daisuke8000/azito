//! Puts two values in the order that sqlite3 uses for comparisons and for `ORDER BY`.
//!
//! The values are compared as they are. Converting them by the affinity of a column comes before this.

const std = @import("std");
const Hasher = std.hash.Wyhash;
const Order = std.math.Order;
const Value = @import("record.zig").Value;
const testing = std.testing;

/// How text is compared. These are the collations that sqlite3 has built in.
pub const Collation = enum {
    /// By the bytes.
    binary,
    /// Like `binary`, but the ASCII letters `A` to `Z` count as `a` to `z`.
    nocase,
    /// Like `binary`, but spaces at the end do not count. Other white space does.
    rtrim,

    /// Finds the collation that is called `name` in SQL. The case of ASCII letters does not matter.
    pub fn parse(name: []const u8) error{UnknownCollation}!Collation {
        for (std.enums.values(Collation)) |collation| {
            if (std.ascii.eqlIgnoreCase(name, @tagName(collation))) return collation;
        }
        return error.UnknownCollation;
    }
};

/// Returns whether `a` comes before `b`, after it, or counts as equal to it. NULL comes first, then
/// numbers, text, and blobs. `collation` applies only when both are text.
///
/// Two NULLs are `.eq`, as in `ORDER BY` and `IS`. For `=` and `<`, where NULL makes the answer
/// NULL, the caller has to look for NULL first. NaN counts as NULL, because sqlite3 stores it so.
///
/// In a UTF-16 database, sqlite3 compares the UTF-16 bytes for `.binary`, but converts the text to
/// UTF-8 for the other collations. The caller has to pass text in that form.
pub fn order(a: Value, b: Value, collation: Collation) Order {
    const by_class = std.math.order(@backingInt(Class.of(a)), @backingInt(Class.of(b)));
    if (by_class != .eq) return by_class;
    return switch (Class.of(a)) {
        .null => .eq,
        .number => orderNumbers(a, b),
        .text => orderText(a.text, b.text, collation),
        .blob => std.mem.order(u8, a.blob, b.blob),
    };
}

/// NaN counts as NULL, because sqlite3 stores it so.
pub fn isNull(value: Value) bool {
    return Class.of(value) == .null;
}

/// Values of different classes are in the order of the classes.
const Class = enum(u2) {
    null,
    number,
    text,
    blob,

    fn of(value: Value) Class {
        return switch (value) {
            .null => .null,
            .integer => .number,
            .real => |real| if (std.math.isNan(real)) .null else .number,
            .text => .text,
            .blob => .blob,
        };
    }
};

/// Both values are integers or reals, and neither is NaN.
fn orderNumbers(a: Value, b: Value) Order {
    return switch (a) {
        .integer => |x| switch (b) {
            .integer => |y| std.math.order(x, y),
            .real => |y| orderIntegerReal(x, y),
            else => unreachable,
        },
        .real => |x| switch (b) {
            .integer => |y| orderIntegerReal(y, x).invert(),
            .real => |y| std.math.order(x, y),
            else => unreachable,
        },
        else => unreachable,
    };
}

/// Compares the exact values. Converting the integer to a real would round it from 2^53 on.
fn orderIntegerReal(integer: i64, real: f64) Order {
    if (real < -0x1p63) return .gt;
    if (real >= 0x1p63) return .lt;
    const whole: i64 = @trunc(real);
    if (integer != whole) return std.math.order(integer, whole);
    // Only the fraction of the real can still make a difference.
    return std.math.order(@trunc(real), real);
}

fn orderText(a: []const u8, b: []const u8, collation: Collation) Order {
    return switch (collation) {
        .binary => std.mem.order(u8, a, b),
        .nocase => orderNocase(a, b),
        .rtrim => std.mem.order(u8, std.mem.trimEnd(u8, a, " "), std.mem.trimEnd(u8, b, " ")),
    };
}

/// When both texts have a NUL at the same place and are equal up to it, sqlite3 does not look at
/// the bytes after it. Then only the lengths count.
fn orderNocase(a: []const u8, b: []const u8) Order {
    const len = @min(a.len, b.len);
    for (a[0..len], b[0..len]) |x, y| {
        const by_letter = std.math.order(std.ascii.toLower(x), std.ascii.toLower(y));
        if (by_letter != .eq) return by_letter;
        if (x == 0) break;
    }
    return std.math.order(a.len, b.len);
}

/// Compares a text or a blob that is read in pieces with another one, and gives the same answer as `order`. So a long value
/// does not have to be in memory as a whole.
///
/// Give the pieces to `add` in order until it returns an answer. If it has none after `needed_len` bytes, `end` has it.
pub const PieceOrder = struct {
    /// Without the spaces at the end, if they do not count.
    other: []const u8,
    collation: Collation,
    /// The length of the value that is read in pieces.
    len: usize,
    /// How many bytes from its start can matter, at most.
    needed_len: usize,
    added_len: usize = 0,
    /// Spaces that count only if something else comes after them.
    spaces: ?Spaces = null,

    const Spaces = struct {
        offset: usize,
        /// The answer if they count.
        order: Order,
    };

    /// `len` is the length of the value that is read in pieces. For blobs, `collation` is `.binary`.
    pub fn init(len: usize, other: []const u8, collation: Collation) PieceOrder {
        return .{
            .other = if (collation == .rtrim) std.mem.trimEnd(u8, other, " ") else other,
            .collation = collation,
            .len = len,
            .needed_len = if (collation == .rtrim) len else @min(len, other.len),
        };
    }

    /// Takes the next bytes. Returns whether the value comes before `other` or after it as soon as that is known.
    pub fn add(self: *PieceOrder, piece: []const u8) ?Order {
        for (piece) |byte| {
            const offset = self.added_len;
            self.added_len += 1;
            if (self.spaces) |spaces| {
                if (byte == ' ') continue;
                return spaces.order;
            }
            const by_byte: Order = if (offset == self.other.len) .gt else switch (self.collation) {
                .binary, .rtrim => std.math.order(byte, self.other[offset]),
                .nocase => std.math.order(std.ascii.toLower(byte), std.ascii.toLower(self.other[offset])),
            };
            if (by_byte != .eq) {
                if (self.collation != .rtrim or byte != ' ') return by_byte;
                self.spaces = .{ .offset = offset, .order = by_byte };
            } else if (self.collation == .nocase and byte == 0) {
                // As in `orderNocase`, only the lengths count after this.
                return std.math.order(self.len, self.other.len);
            }
        }
        return null;
    }

    /// The answer after all the needed bytes were added and `add` returned none.
    pub fn end(self: *const PieceOrder) Order {
        return std.math.order(if (self.spaces) |spaces| spaces.offset else self.len, self.other.len);
    }
};

/// Adds `value` to `hasher`, so that values for which `order` gives `.eq` with `collation` have the same hash.
pub fn hash(hasher: *Hasher, value: Value, collation: Collation) void {
    hasher.update(&.{@backingInt(Class.of(value))});
    switch (Class.of(value)) {
        .null => {},
        .number => hashNumber(hasher, value),
        .text => hashText(hasher, value.text, collation),
        .blob => hashBytes(hasher, value.blob),
    }
}

/// A real number that is equal to an integer has the hash of that integer. This includes -0.0.
fn hashNumber(hasher: *Hasher, value: Value) void {
    const integer = switch (value) {
        .integer => |integer| integer,
        .real => |real| whole: {
            if (real >= -0x1p63 and real < 0x1p63 and @trunc(real) == real) break :whole @as(i64, @trunc(real));
            return hasher.update(std.mem.asBytes(&real));
        },
        else => unreachable,
    };
    hasher.update(std.mem.asBytes(&integer));
}

fn hashText(hasher: *Hasher, text: []const u8, collation: Collation) void {
    switch (collation) {
        .binary => hashBytes(hasher, text),
        .rtrim => hashBytes(hasher, std.mem.trimEnd(u8, text, " ")),
        .nocase => {
            // After a NUL, only the length counts, as in `orderNocase`.
            var rest = text[0 .. std.mem.findScalar(u8, text, 0) orelse text.len];
            var buffer: [64]u8 = undefined;
            while (rest.len > 0) {
                const len = @min(rest.len, buffer.len);
                hasher.update(std.ascii.lowerString(&buffer, rest[0..len]));
                rest = rest[len..];
            }
            hashLength(hasher, text.len);
        },
    }
}

/// The length keeps the bytes of one value apart from those of the next.
fn hashBytes(hasher: *Hasher, bytes: []const u8) void {
    hasher.update(bytes);
    hashLength(hasher, bytes.len);
}

fn hashLength(hasher: *Hasher, len: usize) void {
    hasher.update(std.mem.asBytes(&len));
}

/// Checks the order of `a` and `b` in both directions.
fn expectOrder(expected: Order, a: Value, b: Value, collation: Collation) !void {
    errdefer std.debug.print("{any} and {any} with {t}\n", .{ a, b, collation });
    try testing.expectEqual(expected, order(a, b, collation));
    try testing.expectEqual(expected.invert(), order(b, a, collation));
}

test "compare: classes come in the order NULL, numbers, text, blobs" {
    const ascending = [_]Value{ .null, .{ .integer = 5 }, .{ .real = std.math.inf(f64) }, .{ .text = "" }, .{ .text = "a" }, .{ .blob = "" }, .{ .blob = "a" } };
    for (std.enums.values(Collation)) |collation| {
        for (ascending, 0..) |a, i| {
            for (ascending, 0..) |b, j| try expectOrder(std.math.order(i, j), a, b, collation);
        }
        try expectOrder(.eq, .null, .{ .real = std.math.nan(f64) }, collation);
        try expectOrder(.lt, .{ .real = -std.math.nan(f64) }, .{ .integer = std.math.minInt(i64) }, collation);
    }
}

test "compare: integers and reals are compared without rounding" {
    const max = std.math.maxInt(i64);
    const min = std.math.minInt(i64);
    for ([_]struct { Order, i64, f64 }{
        .{ .eq, 0, -0.0 },
        .{ .lt, 1, 1.5 },
        .{ .gt, -1, -1.5 },
        .{ .gt, 0, -5e-324 },
        .{ .lt, 0, 5e-324 },
        .{ .eq, 9007199254740992, 9007199254740992.0 },
        .{ .gt, 9007199254740993, 9007199254740992.0 },
        .{ .lt, -9007199254740993, -9007199254740992.0 },
        .{ .lt, max, 0x1p63 },
        .{ .gt, max, 0x1.fffffffffffffp62 },
        .{ .eq, min, -0x1p63 },
        .{ .gt, min, -0x1.0000000000001p63 },
        .{ .lt, max, std.math.inf(f64) },
        .{ .gt, min, -std.math.inf(f64) },
    }) |case| {
        const expected, const integer, const real = case;
        try expectOrder(expected, .{ .integer = integer }, .{ .real = real }, .binary);
    }
    try expectOrder(.gt, .{ .integer = max }, .{ .integer = max - 1 }, .binary);
    try expectOrder(.eq, .{ .real = 0.0 }, .{ .real = -0.0 }, .binary);
    try expectOrder(.lt, .{ .real = 0.3 }, .{ .real = 0.1 + @as(f64, 0.2) }, .binary);
}

test "compare: each collation orders text in its own way" {
    for ([_]struct { []const u8, []const u8, [3]Order }{
        // The orders are for binary, nocase and rtrim.
        .{ "a", "a", .{ .eq, .eq, .eq } },
        .{ "a", "ab", .{ .lt, .lt, .lt } },
        .{ "a", "A", .{ .gt, .eq, .gt } },
        .{ "ab", "B", .{ .gt, .lt, .gt } },
        .{ "é", "É", .{ .gt, .gt, .gt } },
        .{ "z", "é", .{ .lt, .lt, .lt } },
        // `_` is between the capital and the small letters.
        .{ "_", "A", .{ .gt, .lt, .gt } },
        .{ "a", "a  ", .{ .lt, .lt, .eq } },
        .{ "", "  ", .{ .lt, .lt, .eq } },
        .{ "a", "a\t", .{ .lt, .lt, .lt } },
        .{ "a", "a \t", .{ .lt, .lt, .lt } },
        .{ " a", "a", .{ .lt, .lt, .lt } },
        .{ "a\x00b", "a\x00c", .{ .lt, .eq, .lt } },
        .{ "a\x00bb", "a\x00c", .{ .lt, .gt, .lt } },
        .{ "a", "a\x00", .{ .lt, .lt, .lt } },
        .{ "a\x00b", "aa", .{ .lt, .lt, .lt } },
    }) |case| {
        const a, const b, const expected = case;
        for (std.enums.values(Collation), expected) |collation, one| try expectOrder(one, .{ .text = a }, .{ .text = b }, collation);
    }
}

test "compare: a collation does not apply to blobs" {
    for (std.enums.values(Collation)) |collation| {
        try expectOrder(.gt, .{ .blob = "a" }, .{ .blob = "A" }, collation);
        try expectOrder(.lt, .{ .blob = "a" }, .{ .blob = "a " }, collation);
        try expectOrder(.gt, .{ .blob = "a" }, .{ .text = "a" }, collation);
    }
}

test "compare: collations are found by name in any case, and no others" {
    try testing.expectEqual(.binary, try Collation.parse("BINARY"));
    try testing.expectEqual(.nocase, try Collation.parse("NoCase"));
    try testing.expectEqual(.rtrim, try Collation.parse("rtrim"));
    for ([_][]const u8{ "", "nope", "nocase ", " nocase", "nocas", "nocase\x00", "nocasé" }) |name| {
        try testing.expectError(error.UnknownCollation, Collation.parse(name));
    }
}

fn hashOf(value: Value, collation: Collation) u64 {
    var hasher: Hasher = .init(0);
    hash(&hasher, value, collation);
    return hasher.final();
}

test "compare: the order of any three values fits together" {
    const values = [_]Value{
        .null,                                .{ .real = std.math.nan(f64) },
        .{ .integer = std.math.minInt(i64) }, .{ .real = -0x1p63 },
        .{ .integer = 0 },                    .{ .real = -0.0 },
        .{ .integer = 9007199254740992 },     .{ .real = 9007199254740992.0 },
        .{ .integer = 9007199254740993 },     .{ .integer = std.math.maxInt(i64) },
        .{ .real = 0x1p63 },                  .{ .real = std.math.inf(f64) },
        .{ .text = "" },                      .{ .text = " " },
        .{ .text = "a" },                     .{ .text = "A" },
        .{ .text = "a " },                    .{ .text = "A  " },
        .{ .text = "a\t" },                   .{ .text = "a b" },
        .{ .text = "_" },                     .{ .text = "a\x00" },
        .{ .text = "a\x00b" },                .{ .text = "A\x00c" },
        .{ .text = "a\x00b " },               .{ .text = "a\x00cc" },
        .{ .text = "\xff" },
        .{ .text = "é" },
        .{ .blob = "" },                      .{ .blob = "a" },
        .{ .blob = "A" },                     .{ .blob = "a " },
    };
    for (std.enums.values(Collation)) |collation| {
        for (values) |a| {
            try testing.expectEqual(.eq, order(a, a, collation));
            for (values) |b| {
                const ab = order(a, b, collation);
                try expectOrder(ab, a, b, collation);
                // Here no two values that differ have the same hash by chance.
                try testing.expectEqual(ab == .eq, hashOf(a, collation) == hashOf(b, collation));
                for (values) |c| {
                    errdefer std.debug.print("{any}, {any} and {any} with {t}\n", .{ a, b, c, collation });
                    const bc = order(b, c, collation);
                    // `a <= b <= c` means `a <= c`, and it is `a < c` if either step is `<`.
                    if (ab == .gt or bc == .gt) continue;
                    try testing.expectEqual(if (ab == .eq) bc else .lt, order(a, c, collation));
                }
            }
        }
    }
}

test "compare: a text in pieces has the same order as in one piece" {
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    // With so few letters, many texts are equal or differ only in case, in the spaces at the end, or after a NUL.
    const letters = "aAbB  \x00\x01";
    var counts: [3]usize = @splat(0);
    for (0..50_000) |_| {
        var buffers: [2][8]u8 = undefined;
        var texts: [2][]const u8 = undefined;
        for (&buffers, &texts) |*buffer, *bytes| {
            for (buffer) |*byte| byte.* = letters[random.uintLessThan(usize, letters.len)];
            bytes.* = buffer[0..random.uintAtMost(usize, buffer.len)];
        }
        // Often the same start, so that the ends matter.
        if (random.boolean()) @memcpy(buffers[1][0..4], buffers[0][0..4]);
        for (std.enums.values(Collation)) |collation| {
            errdefer std.debug.print("{t}: {x} and {x}\n", .{ collation, texts[0], texts[1] });
            const expected = order(.{ .text = texts[0] }, .{ .text = texts[1] }, collation);
            counts[@backingInt(collation)] += @intFromBool(expected == .eq);
            for (1..4) |piece_len| {
                var pieces: PieceOrder = .init(texts[0].len, texts[1], collation);
                var rest = texts[0][0..pieces.needed_len];
                const actual = while (rest.len > 0) {
                    const piece = rest[0..@min(piece_len, rest.len)];
                    if (pieces.add(piece)) |found| break found;
                    rest = rest[piece.len..];
                } else pieces.end();
                try testing.expectEqual(expected, actual);
            }
        }
    }
    for (counts) |count| try testing.expect(count > 100);
}
