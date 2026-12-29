//! Converts text encodings.

const std = @import("std");
const Allocator = std.mem.Allocator;
const TextEncoding = @import("header.zig").TextEncoding;
const testing = std.testing;

/// The character put in place of anything that does not form a valid character.
const replacement = 0xfffd;

/// Converts `bytes` in `encoding` to UTF-8. The caller frees the returned bytes with `gpa`. Bytes
/// that are already UTF-8 are copied as they are, without checking that they are valid.
pub fn toUtf8(gpa: Allocator, bytes: []const u8, encoding: TextEncoding) Allocator.Error![]u8 {
    return switch (encoding) {
        .utf8 => gpa.dupe(u8, bytes),
        .utf16le => utf16ToUtf8(gpa, bytes, .little),
        .utf16be => utf16ToUtf8(gpa, bytes, .big),
    };
}

/// Converts UTF-16 `bytes` to UTF-8. The caller frees the returned bytes with `gpa`. Each unpaired
/// surrogate becomes one U+FFFD. If the length is odd, the last byte is not read.
pub fn utf16ToUtf8(gpa: Allocator, bytes: []const u8, endian: std.builtin.Endian) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var rest = bytes;
    while (takeCodepoint(&rest, endian)) |codepoint| {
        var buffer: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(codepoint, &buffer) catch unreachable; // Surrogates are never returned.
        try out.appendSlice(gpa, buffer[0..len]);
    }
    return out.toOwnedSlice(gpa);
}

/// Converts UTF-8 `bytes` to UTF-16. The caller frees the returned bytes with `gpa`. Each byte that
/// is not part of a valid character becomes one U+FFFD.
pub fn utf8ToUtf16(gpa: Allocator, bytes: []const u8, endian: std.builtin.Endian) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var rest = bytes;
    while (rest.len > 0) {
        const codepoint, const len = firstCodepoint(rest) orelse .{ replacement, 1 };
        rest = rest[len..];
        if (codepoint < 0x10000) {
            try appendUnit(gpa, &out, @intCast(codepoint), endian);
        } else {
            const offset = codepoint - 0x10000;
            try appendUnit(gpa, &out, @intCast(0xd800 + (offset >> 10)), endian);
            try appendUnit(gpa, &out, @intCast(0xdc00 + (offset & 0x3ff)), endian);
        }
    }
    return out.toOwnedSlice(gpa);
}

/// The first character and its length in UTF-8. null if the bytes do not start with a valid
/// character.
fn firstCodepoint(bytes: []const u8) ?struct { u21, usize } {
    const len = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return null;
    if (len > bytes.len) return null;
    return .{ std.unicode.utf8Decode(bytes[0..len]) catch return null, len };
}

fn appendUnit(gpa: Allocator, out: *std.ArrayList(u8), unit: u16, endian: std.builtin.Endian) Allocator.Error!void {
    var bytes: [2]u8 = undefined;
    std.mem.writeInt(u16, &bytes, unit, endian);
    try out.appendSlice(gpa, &bytes);
}

/// Takes the next character. Returns null if there are fewer than 2 bytes.
fn takeCodepoint(rest: *[]const u8, endian: std.builtin.Endian) ?u21 {
    const first = peekUnit(rest.*, endian) orelse return null;
    rest.* = rest.*[2..];
    switch (first) {
        0xd800...0xdbff => {
            const second = peekUnit(rest.*, endian) orelse return replacement;
            // If they do not form a pair, the next 2 bytes are read again as a separate character.
            if (second < 0xdc00 or second > 0xdfff) return replacement;
            rest.* = rest.*[2..];
            return 0x10000 + (@as(u21, first - 0xd800) << 10 | (second - 0xdc00));
        },
        0xdc00...0xdfff => return replacement,
        else => return first,
    }
}

fn peekUnit(bytes: []const u8, endian: std.builtin.Endian) ?u16 {
    if (bytes.len < 2) return null;
    return std.mem.readInt(u16, bytes[0..2], endian);
}

/// Lays out `units` in both byte orders and checks that both become `expected`. `tail` is added at
/// the end as bytes.
fn checkUtf16(expected: []const u8, units: []const u16, tail: []const u8) !void {
    const bytes = try testing.allocator.alloc(u8, units.len * 2 + tail.len);
    defer testing.allocator.free(bytes);
    @memcpy(bytes[units.len * 2 ..], tail);
    for ([_]std.builtin.Endian{ .little, .big }) |endian| {
        for (units, 0..) |unit, i| std.mem.writeInt(u16, bytes[i * 2 ..][0..2], unit, endian);
        const actual = try utf16ToUtf8(testing.allocator, bytes, endian);
        defer testing.allocator.free(actual);
        try testing.expectEqualStrings(expected, actual);
    }
}

test "text: UTF-16 at every length boundary of UTF-8 is converted" {
    try checkUtf16("", &.{}, "");
    try checkUtf16("\x00\x7f", &.{ 0, 0x7f }, "");
    try checkUtf16("\u{80}\u{7ff}", &.{ 0x80, 0x7ff }, "");
    try checkUtf16("\u{800}\u{d7ff}\u{e000}\u{ffff}", &.{ 0x800, 0xd7ff, 0xe000, 0xffff }, "");
    try checkUtf16("\u{10000}\u{1f600}\u{10ffff}", &.{ 0xd800, 0xdc00, 0xd83d, 0xde00, 0xdbff, 0xdfff }, "");
}

test "text: unpaired surrogates become U+FFFD and the next character is kept" {
    try checkUtf16("a\u{fffd}", &.{ 'a', 0xd800 }, "");
    try checkUtf16("\u{fffd}a", &.{ 0xd800, 'a' }, "");
    try checkUtf16("\u{fffd}a", &.{ 0xdc00, 'a' }, "");
    try checkUtf16("\u{fffd}\u{fffd}", &.{ 0xdc00, 0xd800 }, "");
    try checkUtf16("\u{fffd}\u{1f600}", &.{ 0xd83d, 0xd83d, 0xde00 }, "");
    try checkUtf16("\u{1f600}\u{fffd}", &.{ 0xd83d, 0xde00, 0xde00 }, "");
}

test "text: the last byte of an odd length is not read" {
    try checkUtf16("", &.{}, "\xd8");
    try checkUtf16("a", &.{'a'}, "b");
    try checkUtf16("\u{fffd}", &.{0xd83d}, "\xde");
}

test "text: random UTF-16 always becomes valid UTF-8" {
    var prng: std.Random.DefaultPrng = .init(0);
    const random = prng.random();
    var buffer: [33]u8 = undefined;
    for (0..20_000) |_| {
        const bytes = buffer[0..random.uintAtMost(usize, buffer.len)];
        random.bytes(bytes);
        // Plain random bytes contain few surrogates, so push about half of them that way.
        for (bytes) |*byte| {
            if (random.boolean()) byte.* = 0xd8 | (byte.* & 7);
        }
        for ([_]std.builtin.Endian{ .little, .big }) |endian| {
            const text = try utf16ToUtf8(testing.allocator, bytes, endian);
            defer testing.allocator.free(text);
            try testing.expect(std.unicode.utf8ValidateSlice(text));
        }
    }
}

test "text: running out of memory is reported without a leak" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator) !void {
            gpa.free(try utf16ToUtf8(gpa, &@as([400]u8, @splat('a')), .little));
        }
    }.run, .{});
}

test "text: UTF-8 becomes UTF-16 and comes back" {
    const source = "\x00a\u{7ff}\u{800}\u{d7ff}\u{e000}\u{ffff}\u{10000}\u{1f600}\u{10ffff}";
    for ([_]std.builtin.Endian{ .little, .big }, [_]TextEncoding{ .utf16le, .utf16be }) |endian, encoding| {
        const encoded = try utf8ToUtf16(testing.allocator, source, endian);
        defer testing.allocator.free(encoded);
        try testing.expectEqual(2 * 13, encoded.len);
        const decoded = try toUtf8(testing.allocator, encoded, encoding);
        defer testing.allocator.free(decoded);
        try testing.expectEqualStrings(source, decoded);
    }
    const big = try utf8ToUtf16(testing.allocator, "列\u{1f600}", .big);
    defer testing.allocator.free(big);
    try testing.expectEqualSlices(u8, "\x52\x17\xd8\x3d\xde\x00", big);
}

test "text: every byte that is not UTF-8 becomes U+FFFD" {
    for ([_]struct { []const u8, []const u8 }{
        .{ "a\xff", "a\u{fffd}" },
        .{ "\xe5\x88", "\u{fffd}\u{fffd}" },
        .{ "\xc0\x80b", "\u{fffd}\u{fffd}b" },
        .{ "\xed\xa0\x80", "\u{fffd}\u{fffd}\u{fffd}" }, // A surrogate.
    }) |case| {
        const encoded = try utf8ToUtf16(testing.allocator, case[0], .little);
        defer testing.allocator.free(encoded);
        const decoded = try utf16ToUtf8(testing.allocator, encoded, .little);
        defer testing.allocator.free(decoded);
        try testing.expectEqualStrings(case[1], decoded);
    }
}

test "text: running out of memory in UTF-8 is reported without a leak" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator) !void {
            gpa.free(try utf8ToUtf16(gpa, &@as([400]u8, @splat('a')), .big));
        }
    }.run, .{});
}
