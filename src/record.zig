//! Splits the content bytes of a row into a sequence of values.
//!
//! The content is, in order, the header length (which includes itself), the serial type of each
//! value, and the values. The length and the serial types are varints.

const std = @import("std");
const number = @import("number.zig");
const testing = std.testing;

/// The errors of splitting the content.
pub const Error = error{
    /// The header or a value goes past the end of the content, bytes are left after the last value,
    /// or there is a serial type that is not used.
    Corrupt,
};

/// A value just as it is stored in the content.
pub const Value = union(enum) {
    null,
    integer: i64,
    real: f64,
    /// Bytes in the encoding of the file. Points into the original content.
    text: []const u8,
    /// Points into the original content.
    blob: []const u8,
};

/// Where one value is in the content. It is always inside the content.
pub const Field = struct {
    serial_type: u64,
    /// Counts from the start of the content.
    offset: usize,
    len: usize,

    /// Turns `bytes`, which are the `len` bytes at `offset`, into the value. It points into `bytes`.
    pub fn decode(self: Field, bytes: []const u8) Error!Value {
        return decodeValue(self.serial_type, bytes);
    }
};

/// Finds the values one by one from the header alone. So the values themselves can be left out, or
/// read later.
pub const Fields = struct {
    /// The serial types not read yet.
    types: []const u8,
    /// Where the next value starts.
    offset: usize,
    /// The length of the whole content.
    content_len: usize,

    /// The length of the header of a content that is `content_len` bytes long and starts with
    /// `start`. A few bytes are enough.
    pub fn headerLen(start: []const u8, content_len: usize) Error!usize {
        const header_len = try readVarint(start);
        if (header_len.value < header_len.len or header_len.value > content_len) return error.Corrupt;
        return @intCast(header_len.value);
    }

    /// `header` is as long as `headerLen` says. Keep it while this is in use.
    pub fn init(header: []const u8, content_len: usize) Error!Fields {
        return .{ .types = header[(try readVarint(header)).len..], .offset = header.len, .content_len = content_len };
    }

    /// Returns where the next value is, or null when there are no more. Bytes left after the last
    /// value are an error of that value. After an error this does not advance, and calling it again
    /// gives the same error.
    pub fn next(self: *Fields) Error!?Field {
        const left = self.content_len - self.offset;
        // Bytes can be left here only when the header has no serial types.
        if (self.types.len == 0) return if (left == 0) null else error.Corrupt;
        const serial_type = try readVarint(self.types);
        // Compare the length in 64 bits. On a 32-bit machine it may not fit in usize.
        const wide_len = try valueLen(serial_type.value);
        if (wide_len > left) return error.Corrupt;
        const len: usize = @intCast(wide_len);
        const types = self.types[serial_type.len..];
        if (types.len == 0 and left > len) return error.Corrupt;
        defer {
            self.types = types;
            self.offset += len;
        }
        return .{ .serial_type = serial_type.value, .offset = self.offset, .len = len };
    }
};

/// Reads values one by one from the start. The content is not copied, so keep it while the values
/// are in use.
pub const Reader = struct {
    payload: []const u8,
    fields: Fields,
    /// The number of values read. Once `next` has returned null, this is the number of values in
    /// the row.
    count: usize = 0,

    /// `payload` is the whole content in one contiguous piece.
    pub fn init(payload: []const u8) Error!Reader {
        const header = payload[0..try Fields.headerLen(payload, payload.len)];
        return .{ .payload = payload, .fields = try .init(header, payload.len) };
    }

    /// Returns the next value. Returns null when there are no more values, and `.null` when the
    /// value is NULL. A row written before a column was added runs out of values before the columns
    /// of the table do. Bytes left after the last value are an error of that value, so a caller that
    /// stops there sees it too. After an error this does not advance, and calling it again gives the
    /// same error.
    pub fn next(self: *Reader) Error!?Value {
        const field = try self.fields.next() orelse return null;
        const value = try field.decode(self.payload[field.offset..][0..field.len]);
        self.count += 1;
        return value;
    }
};

fn readVarint(bytes: []const u8) Error!number.Varint {
    return number.readVarint(bytes) catch |err| switch (err) {
        error.Truncated => error.Corrupt,
    };
}

/// The number of bytes in a value, as given by its serial type.
fn valueLen(serial_type: u64) Error!u64 {
    return switch (serial_type) {
        0, 8, 9 => 0,
        1...4 => serial_type,
        5 => 6,
        6, 7 => 8,
        10, 11 => error.Corrupt,
        else => (serial_type - 12) / 2,
    };
}

/// The length of `bytes` is what `valueLen` returned.
fn decodeValue(serial_type: u64, bytes: []const u8) Error!Value {
    return switch (serial_type) {
        0 => .null,
        1 => readInt(i8, bytes),
        2 => readInt(i16, bytes),
        3 => readInt(i24, bytes),
        4 => readInt(i32, bytes),
        5 => readInt(i48, bytes),
        6 => readInt(i64, bytes),
        7 => {
            const real: f64 = @bitCast((try readInt(i64, bytes)).integer);
            return if (std.math.isNan(real)) .null else .{ .real = real };
        },
        8 => .{ .integer = 0 },
        9 => .{ .integer = 1 },
        10, 11 => error.Corrupt,
        else => if (serial_type % 2 == 0) .{ .blob = bytes } else .{ .text = bytes },
    };
}

fn readInt(comptime T: type, bytes: []const u8) Error!Value {
    const value = number.readInt(T, bytes) catch |err| switch (err) {
        error.Truncated => return error.Corrupt,
    };
    return .{ .integer = value };
}

/// Reads all the values and checks that they equal `expected`.
fn expectValues(expected: []const Value, payload: []const u8) !void {
    var reader: Reader = try .init(payload);
    for (expected, 0..) |value, i| {
        errdefer std.debug.print("value {d}\n", .{i});
        try testing.expectEqual(i, reader.count);
        try testing.expectEqualDeep(@as(?Value, value), try reader.next());
    }
    try testing.expectEqual(null, try reader.next());
    try testing.expectEqual(null, try reader.next());
    try testing.expectEqual(expected.len, reader.count);
}

/// Reads the values to the end and returns how many were read. Also checks that text and blobs
/// point inside `payload`.
fn readAll(payload: []const u8) !usize {
    var reader: Reader = try .init(payload);
    const start = @intFromPtr(payload.ptr);
    while (try reader.next()) |value| {
        // Each value needs at least 1 byte of serial type, so the count never exceeds the length of
        // the content.
        try testing.expect(reader.count <= payload.len);
        switch (value) {
            .text, .blob => |bytes| {
                const offset = @intFromPtr(bytes.ptr) - start;
                try testing.expect(offset <= payload.len and bytes.len <= payload.len - offset);
            },
            .real => |real| try testing.expect(!std.math.isNan(real)),
            .null, .integer => {},
        }
    }
    return reader.count;
}

/// A content that has each serial type once.
const every_type = "\x0f" ++ "\x00\x01\x02\x03\x04\x05\x06\x07\x08\x09\x0c\x0d\x12\x13" ++
    "\xfe" ++ "\xff\x7f" ++ "\x80\x00\x00" ++ "\x7f\xff\xff\xff" ++ "\x80\x00\x00\x00\x00\x00" ++
    "\x80\x00\x00\x00\x00\x00\x00\x00" ++ "\xbf\xf8\x00\x00\x00\x00\x00\x00" ++ "\x00\xff\x01" ++ "abc";

test "record: every type is read" {
    try expectValues(&.{
        .null,
        .{ .integer = -2 },
        .{ .integer = -129 },
        .{ .integer = -0x80_0000 },
        .{ .integer = 0x7fff_ffff },
        .{ .integer = -0x8000_0000_0000 },
        .{ .integer = std.math.minInt(i64) },
        .{ .real = -1.5 },
        .{ .integer = 0 },
        .{ .integer = 1 },
        .{ .blob = "" },
        .{ .text = "" },
        .{ .blob = "\x00\xff\x01" },
        .{ .text = "abc" },
    }, every_type);
}

test "record: text and blobs point into the payload" {
    const payload = "\x03\x0f\x0eab";
    var reader: Reader = try .init(payload);
    try testing.expectEqual(payload[3..].ptr, (try reader.next()).?.text.ptr);
    try testing.expectEqual(payload[4..].ptr, (try reader.next()).?.blob.ptr);
}

test "record: the header alone tells where the values are" {
    const header_len = try Fields.headerLen(every_type[0..1], every_type.len);
    var reader: Reader = try .init(every_type);
    // Copy to the exact length, so that no value can be looked at.
    const header = try testing.allocator.dupe(u8, every_type[0..header_len]);
    defer testing.allocator.free(header);
    var fields: Fields = try .init(header, every_type.len);
    while (try fields.next()) |field| {
        try testing.expectEqualDeep(try reader.next(), try field.decode(every_type[field.offset..][0..field.len]));
    }
    try testing.expectEqual(null, try reader.next());
    // A content of another length is noticed at the last value.
    for ([_]usize{ every_type.len - 1, every_type.len + 1 }) |content_len| {
        fields = try .init(header, content_len);
        for (0..13) |_| _ = (try fields.next()).?;
        for (0..2) |_| try testing.expectError(error.Corrupt, fields.next());
    }
}

test "record: NaN is read as NULL and other reals are kept" {
    try expectValues(&.{ .null, .null }, "\x03\x07\x07" ++ "\x7f\xf8\x00\x00\x00\x00\x00\x00" ++ "\xff\xf0\x00\x00\x00\x00\x00\x01");
    try expectValues(&.{.{ .real = std.math.inf(f64) }}, "\x02\x07" ++ "\x7f\xf0\x00\x00\x00\x00\x00\x00");
    var reader: Reader = try .init("\x02\x07" ++ "\x80\x00\x00\x00\x00\x00\x00\x00");
    try testing.expect(std.math.isNegativeZero((try reader.next()).?.real));
}

test "record: a payload may have no values or a longer header length than needed" {
    try expectValues(&.{}, "\x01");
    try expectValues(&.{.{ .integer = 1 }}, "\x80\x03\x09");
}

test "record: broken headers and values are errors" {
    for ([_][]const u8{
        "", // No header length.
        "\x00", // A header shorter than its own length field.
        "\x80\x01",
        "\x02", // A header longer than the content.
        "\xff\xff\xff\xff\xff\xff\xff\xff\xff",
        "\x81", // A header length that is cut short.
        "\x02\x81\x00", // A serial type that goes past the header.
        "\x02\x0a", // An unused serial type.
        "\x02\x0b",
        "\x02\x01", // A value that goes past the content.
        "\x02\x0f",
        "\x0a\xff\xff\xff\xff\xff\xff\xff\xff\xffabc", // The longest text and blob.
        "\x0a\xff\xff\xff\xff\xff\xff\xff\xff\xfeabc",
        "\x06\xa0\x80\x80\x80\x0cabc", // A blob whose length would be 0 if only its lower 32 bits were used.
    }) |payload| {
        errdefer std.debug.print("payload {x}\n", .{payload});
        try testing.expectError(error.Corrupt, readAll(payload));
    }
}

test "record: the reader stays at a broken value" {
    var reader: Reader = try .init("\x04\x09\x0a\x09");
    try testing.expectEqualDeep(@as(?Value, .{ .integer = 1 }), try reader.next());
    for (0..2) |_| {
        try testing.expectError(error.Corrupt, reader.next());
        try testing.expectEqual(1, reader.count);
    }
}

test "record: bytes left after the last value are an error of that value" {
    for ([_]struct { []const u8, usize }{
        .{ "\x01\x00", 0 }, // No serial types.
        .{ "\x80\x02abc", 0 },
        .{ "\x02\x09\x00", 0 }, // The last value takes no bytes.
        .{ "\x02\x01\x05\x06", 0 },
        .{ "\x03\x09\x0fab", 1 },
        .{ every_type ++ "\x00", 13 },
    }) |case| {
        const payload, const readable = case;
        errdefer std.debug.print("payload {x}\n", .{payload});
        var reader: Reader = try .init(payload);
        for (0..readable) |_| try testing.expect(try reader.next() != null);
        for (0..3) |_| {
            try testing.expectError(error.Corrupt, reader.next());
            try testing.expectEqual(readable, reader.count);
        }
    }
}

test "record: a payload cut at any length is an error" {
    for (0..every_type.len) |cut| {
        errdefer std.debug.print("cut {d}\n", .{cut});
        // Copy to the exact length, so that no readable bytes are left after the end.
        const payload = try testing.allocator.dupe(u8, every_type[0..cut]);
        defer testing.allocator.free(payload);
        try testing.expectError(error.Corrupt, readAll(payload));
    }
}

test "record: randomly broken payloads end with values or an error" {
    var prng: std.Random.DefaultPrng = .init(0);
    const random = prng.random();
    var read: usize = 0;
    var corrupt: usize = 0;
    for (0..200_000) |round| {
        errdefer std.debug.print("round {d}\n", .{round});
        var buffer: [every_type.len]u8 = every_type.*;
        const payload = buffer[0..random.uintAtMost(usize, buffer.len)];
        if (random.boolean()) {
            // Change only a few bytes of a valid content. Some rounds do not cut it.
            const whole = if (random.boolean()) buffer[0..] else payload;
            for (0..random.intRangeAtMost(usize, 1, 4)) |_| {
                if (whole.len > 0) whole[random.uintLessThan(usize, whole.len)] = random.int(u8);
            }
            if (readAll(whole)) |_| read += 1 else |err| switch (err) {
                error.Corrupt => corrupt += 1,
                else => return err,
            }
            continue;
        }
        random.bytes(payload);
        // Make the header length likely to fit, so that reading gets as far as the serial types.
        if (payload.len > 0) payload[0] = random.uintAtMost(u8, @intCast(payload.len));
        if (readAll(payload)) |_| read += 1 else |err| switch (err) {
            error.Corrupt => corrupt += 1,
            else => return err,
        }
    }
    try testing.expect(read > 1000);
    try testing.expect(corrupt > 1000);
}
