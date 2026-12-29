//! Reads and writes the numbers that appear in SQLite files. All of them are big-endian.

const std = @import("std");
const testing = std.testing;

/// The errors of reading a number.
pub const Error = error{
    /// The input ended in the middle of a number.
    Truncated,
};

/// The length in bytes of the longest varint (variable-length integer).
pub const max_varint_len = 9;

/// A varint that was read.
pub const Varint = struct {
    value: u64,
    /// The number of bytes used, from 1 to 9.
    len: usize,

    /// The value read as two's complement.
    pub fn signed(self: Varint) i64 {
        return @bitCast(self.value);
    }
};

/// Reads one varint from the start of `bytes`. There may be more bytes after it. Forms longer than
/// the shortest one are accepted.
pub fn readVarint(bytes: []const u8) Error!Varint {
    var value: u64 = 0;
    for (bytes[0..@min(bytes.len, max_varint_len)], 1..) |byte, len| {
        // Only the 9th byte has no continuation bit; all 8 of its bits are value.
        if (len == max_varint_len) return .{ .value = value << 8 | byte, .len = len };
        value = value << 7 | (byte & 0x7f);
        if (byte & 0x80 == 0) return .{ .value = value, .len = len };
    }
    return error.Truncated;
}

/// The number of bytes in the shortest form of `value`. Pass signed values through `@bitCast`.
pub fn varintLen(value: u64) usize {
    var len: usize = 1;
    var rest = value >> 7;
    while (rest != 0 and len < max_varint_len) : (rest >>= 7) len += 1;
    return len;
}

/// Writes the shortest form at the start of `buffer` and returns the written part. Pass signed
/// values through `@bitCast`.
pub fn writeVarint(buffer: *[max_varint_len]u8, value: u64) []u8 {
    const out = buffer[0..varintLen(value)];
    var rest = value;
    var i = out.len;
    if (out.len == max_varint_len) {
        i -= 1;
        out[i] = @truncate(rest);
        rest >>= 8;
    }
    while (i > 0) {
        i -= 1;
        out[i] = @as(u8, @as(u7, @truncate(rest))) | 0x80;
        rest >>= 7;
    }
    if (out.len < max_varint_len) out[out.len - 1] &= 0x7f;
    return out;
}

/// The number of bytes in the fixed-width integer `T`. `@sizeOf` cannot be used, because it
/// includes padding for i24 and i48.
pub fn intLen(comptime T: type) comptime_int {
    return switch (T) {
        i8, i16, i24, i32, i48, i64 => @divExact(@bitSizeOf(T), 8),
        else => @compileError("not an integer type of the file format: " ++ @typeName(T)),
    };
}

/// Reads one integer from the start of `bytes`. There may be more bytes after it.
pub fn readInt(comptime T: type, bytes: []const u8) Error!T {
    const len = comptime intLen(T);
    if (bytes.len < len) return error.Truncated;
    return std.mem.readInt(T, bytes[0..len], .big);
}

/// Writes a fixed-width integer to `buffer`.
pub fn writeInt(comptime T: type, buffer: *[intLen(T)]u8, value: T) void {
    std.mem.writeInt(T, buffer, value, .big);
}

/// Checks that a written value reads back the same, that it is in the shortest form, and that
/// cutting it anywhere is an error.
fn checkVarint(value: u64) !void {
    errdefer std.debug.print("value 0x{x}\n", .{value});
    var buffer: [max_varint_len]u8 = undefined;
    const bytes = writeVarint(&buffer, value);
    const read = try readVarint(bytes);
    try testing.expectEqual(value, read.value);
    try testing.expectEqual(bytes.len, read.len);
    try testing.expectEqual(bytes.len, varintLen(value));
    // A form one byte shorter holds only 7 bits per byte. If the value does not fit in that, this
    // form is the shortest.
    if (bytes.len > 1) {
        try testing.expect(value >= @as(u64, 1) << @intCast(7 * (bytes.len - 1)));
    }
    for (0..bytes.len) |cut| try testing.expectError(error.Truncated, readVarint(bytes[0..cut]));
}

const varint_samples = [_]struct { value: u64, bytes: []const u8 }{
    .{ .value = 0, .bytes = "\x00" },
    .{ .value = 0x7f, .bytes = "\x7f" },
    .{ .value = 0x80, .bytes = "\x81\x00" },
    .{ .value = 0x3fff, .bytes = "\xff\x7f" },
    .{ .value = 0x4000, .bytes = "\x81\x80\x00" },
    .{ .value = 0x1f_ffff, .bytes = "\xff\xff\x7f" },
    .{ .value = 0x20_0000, .bytes = "\x81\x80\x80\x00" },
    .{ .value = 0xfff_ffff, .bytes = "\xff\xff\xff\x7f" },
    .{ .value = 0x1000_0000, .bytes = "\x81\x80\x80\x80\x00" },
    .{ .value = 0x7_ffff_ffff, .bytes = "\xff\xff\xff\xff\x7f" },
    .{ .value = 0x8_0000_0000, .bytes = "\x81\x80\x80\x80\x80\x00" },
    .{ .value = 0x3ff_ffff_ffff, .bytes = "\xff\xff\xff\xff\xff\x7f" },
    .{ .value = 0x400_0000_0000, .bytes = "\x81\x80\x80\x80\x80\x80\x00" },
    .{ .value = 0x1_ffff_ffff_ffff, .bytes = "\xff\xff\xff\xff\xff\xff\x7f" },
    .{ .value = 0x2_0000_0000_0000, .bytes = "\x81\x80\x80\x80\x80\x80\x80\x00" },
    .{ .value = 0xff_ffff_ffff_ffff, .bytes = "\xff\xff\xff\xff\xff\xff\xff\x7f" },
    .{ .value = 0x100_0000_0000_0000, .bytes = "\x80\xc0\x80\x80\x80\x80\x80\x80\x00" },
    .{ .value = 0x7fff_ffff_ffff_ffff, .bytes = "\xbf\xff\xff\xff\xff\xff\xff\xff\xff" },
    .{ .value = 0x8000_0000_0000_0000, .bytes = "\xc0\x80\x80\x80\x80\x80\x80\x80\x00" },
    .{ .value = 0xffff_ffff_ffff_ffff, .bytes = "\xff\xff\xff\xff\xff\xff\xff\xff\xff" },
};

test "number: varints at every length boundary have the known bytes" {
    for (varint_samples) |sample| {
        try checkVarint(sample.value);
        var buffer: [max_varint_len]u8 = undefined;
        try testing.expectEqualSlices(u8, sample.bytes, writeVarint(&buffer, sample.value));
        try testing.expectEqual(sample.value, (try readVarint(sample.bytes)).value);
    }
}

test "number: a million random varints round-trip in the shortest form" {
    var prng: std.Random.DefaultPrng = .init(0);
    const random = prng.random();
    var seen: [max_varint_len + 1]usize = @splat(0);
    for (0..1_000_000) |_| {
        // Plain random numbers would almost all take 9 bytes, so vary the number of digits too.
        const value = random.int(u64) >> random.int(u6);
        try checkVarint(value);
        seen[varintLen(value)] += 1;
    }
    for (seen[1..]) |count| try testing.expect(count > 0);
}

test "number: varints are read as two's complement when signed" {
    for ([_]i64{ 0, 1, -1, std.math.maxInt(i64), std.math.minInt(i64) }) |value| {
        var buffer: [max_varint_len]u8 = undefined;
        const bytes = writeVarint(&buffer, @bitCast(value));
        try testing.expectEqual(value, (try readVarint(bytes)).signed());
        if (value < 0) try testing.expectEqual(max_varint_len, bytes.len);
    }
}

test "number: varints in a longer form than needed are read" {
    // Adding 0x80 bytes in front does not change the value, up to 8 bytes in total.
    for (varint_samples) |sample| {
        if (sample.bytes.len >= max_varint_len) continue;
        for (sample.bytes.len + 1..max_varint_len) |len| {
            var bytes: [max_varint_len]u8 = @splat(0x80);
            @memcpy(bytes[len - sample.bytes.len .. len], sample.bytes);
            const read = try readVarint(bytes[0..len]);
            try testing.expectEqual(sample.value, read.value);
            try testing.expectEqual(len, read.len);
            for (0..len) |cut| try testing.expectError(error.Truncated, readVarint(bytes[0..cut]));
        }
    }
    // In the 9-byte form, the last byte carries 8 bits.
    const nine = try readVarint("\x80\x80\x80\x80\x80\x80\x80\x80\xff");
    try testing.expectEqual(Varint{ .value = 0xff, .len = 9 }, nine);
    const nine_carry = try readVarint("\x80\x80\x80\x80\x80\x80\x80\x81\x02");
    try testing.expectEqual(Varint{ .value = 0x102, .len = 9 }, nine_carry);
}

test "number: bytes after a varint are left alone" {
    try testing.expectEqual(Varint{ .value = 0x80, .len = 2 }, try readVarint("\x81\x00\xff"));
    const nine = try readVarint("\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff");
    try testing.expectEqual(Varint{ .value = std.math.maxInt(u64), .len = 9 }, nine);
}

test "number: fixed-width integers have the known bytes" {
    try checkInt(i8, -2, "\xfe");
    try checkInt(i16, 0x0102, "\x01\x02");
    try checkInt(i16, -2, "\xff\xfe");
    try checkInt(i24, 0x010203, "\x01\x02\x03");
    try checkInt(i24, -2, "\xff\xff\xfe");
    try checkInt(i32, 0x01020304, "\x01\x02\x03\x04");
    try checkInt(i32, -2, "\xff\xff\xff\xfe");
    try checkInt(i48, 0x010203040506, "\x01\x02\x03\x04\x05\x06");
    try checkInt(i48, -2, "\xff\xff\xff\xff\xff\xfe");
    try checkInt(i64, 0x0102030405060708, "\x01\x02\x03\x04\x05\x06\x07\x08");
    try checkInt(i64, -2, "\xff\xff\xff\xff\xff\xff\xff\xfe");
}

test "number: fixed-width integers keep their limits" {
    inline for (.{ i8, i16, i24, i32, i48, i64 }) |T| {
        const len = intLen(T);
        try checkInt(T, 0, &@as([len]u8, @splat(0)));
        try checkInt(T, -1, &@as([len]u8, @splat(0xff)));
        var max: [len]u8 = @splat(0xff);
        max[0] = 0x7f;
        try checkInt(T, std.math.maxInt(T), &max);
        var min: [len]u8 = @splat(0);
        min[0] = 0x80;
        try checkInt(T, std.math.minInt(T), &min);
    }
}

/// Checks the written form and the value read back, that cutting it anywhere is an error, and that
/// extra bytes after it are ignored.
fn checkInt(comptime T: type, value: T, bytes: *const [intLen(T)]u8) !void {
    var buffer: [intLen(T) + 1]u8 = @splat(0xaa);
    writeInt(T, buffer[0..intLen(T)], value);
    try testing.expectEqualSlices(u8, bytes, buffer[0..intLen(T)]);
    try testing.expectEqual(0xaa, buffer[intLen(T)]);
    try testing.expectEqual(value, try readInt(T, bytes));
    try testing.expectEqual(value, try readInt(T, &buffer));
    for (0..bytes.len) |cut| try testing.expectError(error.Truncated, readInt(T, bytes[0..cut]));
}
