//! Reads the first 100 bytes of a database file and checks that the values can be used.

const std = @import("std");
const FaultStorage = @import("fault_storage.zig").FaultStorage;
const mem_storage = @import("mem_storage.zig");
const Storage = @import("storage.zig").Storage;
const testing = std.testing;

/// The number of bytes in the header.
pub const len = 100;

const magic = "SQLite format 3\x00";

/// Pages whose usable size is smaller than this cannot be used.
const min_usable_size = 480;

/// The newest known write version and read version.
const max_version = 2;

const max_schema_format = 4;

/// The errors for bad header content.
pub const ParseError = error{
    /// The first 16 bytes are not the magic string of a database.
    NotADatabase,
    /// The magic string matches, but the header is cut short or has a value that the format does
    /// not allow.
    Corrupt,
    /// Newer than the known formats.
    Unsupported,
};

/// Every error that can happen when reading the header.
pub const Error = Storage.Error || ParseError;

/// The encoding of the text in the file.
pub const TextEncoding = enum { utf8, utf16le, utf16be };

/// How freed pages are cleaned up. In the same order as the values of `PRAGMA auto_vacuum`.
pub const AutoVacuum = enum { none, full, incremental };

/// The values in the file header.
pub const Header = struct {
    /// A power of two from 512 to 65536.
    page_size: u32,
    /// 1 means a journal, 2 means a WAL. Above 2, the file may still be read, but not written.
    write_version: u8,
    /// 1 means a journal, 2 means a WAL. 0 is accepted too, as in SQLite.
    read_version: u8,
    /// The number of reserved bytes at the end of each page.
    reserved: u8,
    change_counter: u32,
    /// The number of pages. When the number in the header cannot be used, this is worked out from
    /// the file size. As in SQLite, a last page that is cut short still counts as one.
    page_count: u32,
    /// The first page of the freelist, or 0 if there are no free pages. The range is not checked.
    first_freelist_page: u32,
    freelist_count: u32,
    schema_cookie: u32,
    /// From 1 to 4. It is 0 in a file that has no tables yet.
    schema_format: u32,
    default_cache_size: i32,
    /// The largest root page. Not 0 means auto_vacuum. The range is not checked.
    largest_root_page: u32,
    /// The incremental vacuum flag at offset 64. Meaningless when `largest_root_page` is 0.
    incremental_vacuum: bool,
    /// null means not decided yet; it is treated as UTF-8.
    text_encoding: ?TextEncoding,
    user_version: i32,
    application_id: i32,
    /// The copy of `change_counter` at offset 92.
    version_valid_for: u32,
    /// The version of SQLite that wrote the file. 3.38.0 is 3038000.
    sqlite_version: u32,

    /// The size of the part of a page that can hold content. At least 480.
    pub fn usableSize(self: Header) u32 {
        return self.page_size - self.reserved;
    }

    /// Whether the write version is too new, so that the file can only be read.
    pub fn isReadOnly(self: Header) bool {
        return self.write_version > max_version;
    }

    /// Whether the file is in WAL mode. It is treated as such if either version says WAL.
    pub fn usesWal(self: Header) bool {
        return self.read_version == 2 or self.write_version == 2;
    }

    /// When this file cleans up its freed pages.
    pub fn autoVacuum(self: Header) AutoVacuum {
        if (self.largest_root_page == 0) return .none;
        return if (self.incremental_vacuum) .incremental else .full;
    }
};

/// Reads the header of `file`. A file of size 0 is an empty database, and null is returned.
pub fn read(file: Storage) Error!?Header {
    const file_size = try file.size();
    if (file_size == 0) return null;
    var buffer: [len]u8 = undefined;
    const read_len = try file.readAt(&buffer, 0);
    return try parse(buffer[0..read_len], file_size);
}

/// A header read for checking the file.
pub const Salvaged = struct {
    header: Header,
    /// When false, the recorded page count is larger than the file, and `header.page_count` was
    /// worked out from the file size.
    page_count_fits: bool,
};

/// The same as `read`, except that it is not an error if the only problem is a recorded page count
/// larger than the file.
pub fn readSalvaging(file: Storage) Error!?Salvaged {
    const file_size = try file.size();
    if (file_size == 0) return null;
    var buffer: [len]u8 = undefined;
    const read_len = try file.readAt(&buffer, 0);
    return try parseSalvaging(buffer[0..read_len], file_size);
}

fn parse(bytes: []const u8, file_size: u64) ParseError!Header {
    const salvaged = try parseSalvaging(bytes, file_size);
    return if (salvaged.page_count_fits) salvaged.header else error.Corrupt;
}

/// `bytes` is the header of a file of size `file_size`. It is shorter than 100 bytes only when the
/// file ends there.
fn parseSalvaging(bytes: []const u8, file_size: u64) ParseError!Salvaged {
    if (!std.mem.startsWith(u8, bytes, magic)) return error.NotADatabase;
    if (bytes.len < len) return error.Corrupt;
    const head = bytes[0..len];

    // Checked first, because a newer format may also change the rules for the other values.
    const read_version = head[19];
    if (read_version > max_version) return error.Unsupported;

    const page_size: u32 = switch (readU32At(head, 16) >> 16) {
        1 => 65536,
        512...32768 => |size| if (std.math.isPowerOfTwo(size)) size else return error.Corrupt,
        else => return error.Corrupt,
    };
    const reserved = head[20];
    if (page_size - reserved < min_usable_size) return error.Corrupt;
    // The fractions of one payload to keep on a page. They cannot be changed.
    if (!std.mem.eql(u8, head[21..24], &.{ 64, 32, 32 })) return error.Corrupt;

    const schema_format = readU32At(head, 44);
    if (schema_format > max_schema_format) return error.Unsupported;
    const text_encoding: ?TextEncoding = switch (readU32At(head, 56)) {
        0 => null,
        1 => .utf8,
        2 => .utf16le,
        3 => .utf16be,
        else => return error.Corrupt,
    };

    const change_counter = readU32At(head, 24);
    const version_valid_for = readU32At(head, 92);
    const page_count = try pageCount(readU32At(head, 28), change_counter == version_valid_for, page_size, file_size);
    return .{ .page_count_fits = page_count.fits, .header = .{
        .page_size = page_size,
        .write_version = head[18],
        .read_version = read_version,
        .reserved = reserved,
        .change_counter = change_counter,
        .page_count = page_count.value,
        .first_freelist_page = readU32At(head, 32),
        .freelist_count = readU32At(head, 36),
        .schema_cookie = readU32At(head, 40),
        .schema_format = schema_format,
        .default_cache_size = @bitCast(readU32At(head, 48)),
        .largest_root_page = readU32At(head, 52),
        .incremental_vacuum = readU32At(head, 64) != 0,
        .text_encoding = text_encoding,
        .user_version = @bitCast(readU32At(head, 60)),
        .application_id = @bitCast(readU32At(head, 68)),
        .version_valid_for = version_valid_for,
        .sqlite_version = readU32At(head, 96),
    } };
}

/// `recorded` is the number at offset 28. After a write by an old version that does not know offset
/// 28, `is_current` is false and the number cannot be used. If `fits` is false, `recorded` is
/// larger than the file, and `value` was worked out from the file size.
fn pageCount(recorded: u32, is_current: bool, page_size: u32, file_size: u64) ParseError!struct { value: u32, fits: bool } {
    const in_file = std.math.divCeil(u64, file_size, page_size) catch unreachable; // Never divides by 0.
    if (recorded != 0 and is_current and recorded <= in_file) return .{ .value = recorded, .fits = true };
    const value = std.math.cast(u32, in_file) orelse return error.Corrupt;
    return .{ .value = value, .fits = recorded == 0 or !is_current };
}

fn readU32At(head: *const [len]u8, comptime offset: usize) u32 {
    return std.mem.readInt(u32, head[offset..][0..4], .big);
}

fn zeros(comptime count: usize) *const [count]u8 {
    return comptime &@splat(0);
}

/// A valid header with a different value at every offset. There are ten pages of 4096 bytes.
const sample = magic ++ "\x10\x00" ++ "\x01\x02" ++ "\x0c" ++ "\x40\x20\x20" ++
    "\x01\x02\x03\x04" ++ // 24
    "\x00\x00\x00\x0a" ++ // 28
    "\x00\x00\x00\x07" ++ // 32
    "\x00\x00\x00\x05" ++ // 36
    "\x00\x00\x01\x09" ++ // 40
    "\x00\x00\x00\x04" ++ // 44
    "\xff\xff\xf8\x30" ++ // 48
    "\x00\x00\x00\x06" ++ // 52
    "\x00\x00\x00\x03" ++ // 56
    "\xff\xff\xff\xfe" ++ // 60
    "\x00\x00\x00\x01" ++ // 64
    "\x80\x00\x00\x01" ++ // 68
    zeros(20) ++ // 72
    "\x01\x02\x03\x04" ++ // 92
    "\x00\x2e\x5b\x70"; // 96
const sample_file_size = 10 * 4096;

/// A header like `sample`, with `bytes` in place from `offset` on.
fn patched(offset: usize, bytes: []const u8) [len]u8 {
    var head: [len]u8 = sample.*;
    @memcpy(head[offset..][0..bytes.len], bytes);
    return head;
}

fn parsePatched(offset: usize, bytes: []const u8) ParseError!Header {
    return parse(&patched(offset, bytes), sample_file_size);
}

/// Reads a file with the content `bytes` from a `Storage` in memory. Pass `fault` to inject a
/// failure.
fn readBytes(bytes: []const u8, fault: ?*FaultStorage) Error!?Header {
    var clock: mem_storage.ManualClock = .{};
    var prng: std.Random.DefaultPrng = .init(0);
    var mem: mem_storage.MemStorage = .init(testing.allocator, clock.clock(), prng.random());
    defer mem.deinit();
    const inner = try mem.open();
    var file = inner;
    if (fault) |f| {
        errdefer inner.close();
        file = try f.wrap(inner);
    }
    defer file.close();
    try inner.writeAt(bytes, 0);
    return read(file);
}

test "header: every field is read from its place" {
    const expected: Header = .{
        .page_size = 4096,
        .write_version = 1,
        .read_version = 2,
        .reserved = 12,
        .change_counter = 0x01020304,
        .page_count = 10,
        .first_freelist_page = 7,
        .freelist_count = 5,
        .schema_cookie = 0x109,
        .schema_format = 4,
        .default_cache_size = -2000,
        .largest_root_page = 6,
        .incremental_vacuum = true,
        .text_encoding = .utf16be,
        .user_version = -2,
        .application_id = std.math.minInt(i32) + 1,
        .version_valid_for = 0x01020304,
        .sqlite_version = 3038064,
    };
    try testing.expectEqual(expected, try parse(sample, sample_file_size));
    try testing.expectEqual(4084, expected.usableSize());
    try testing.expectEqual(expected, (try readBytes(sample ++ zeros(sample_file_size - len), null)).?);
}

test "header: each broken rule has its own error" {
    const Case = struct { offset: usize, bytes: []const u8, err: ParseError };
    for ([_]Case{
        .{ .offset = 0, .bytes = "s", .err = error.NotADatabase },
        .{ .offset = 15, .bytes = "\x01", .err = error.NotADatabase },
        // Page sizes 0, 2, 256, 511, 513, 4097, and 65535.
        .{ .offset = 16, .bytes = "\x00\x00", .err = error.Corrupt },
        .{ .offset = 16, .bytes = "\x00\x02", .err = error.Corrupt },
        .{ .offset = 16, .bytes = "\x01\x00", .err = error.Corrupt },
        .{ .offset = 16, .bytes = "\x01\xff", .err = error.Corrupt },
        .{ .offset = 16, .bytes = "\x02\x01", .err = error.Corrupt },
        .{ .offset = 16, .bytes = "\x10\x01", .err = error.Corrupt },
        .{ .offset = 16, .bytes = "\xff\xff", .err = error.Corrupt },
        .{ .offset = 19, .bytes = "\x03", .err = error.Unsupported },
        .{ .offset = 19, .bytes = "\xff", .err = error.Unsupported },
        .{ .offset = 21, .bytes = "\x41", .err = error.Corrupt },
        .{ .offset = 22, .bytes = "\x21", .err = error.Corrupt },
        .{ .offset = 23, .bytes = "\x1f", .err = error.Corrupt },
        // The page count is one more than the file size gives.
        .{ .offset = 28, .bytes = "\x00\x00\x00\x0b", .err = error.Corrupt },
        .{ .offset = 28, .bytes = "\xff\xff\xff\xff", .err = error.Corrupt },
        .{ .offset = 44, .bytes = "\x00\x00\x00\x05", .err = error.Unsupported },
        .{ .offset = 44, .bytes = "\x01\x00\x00\x01", .err = error.Unsupported },
        .{ .offset = 56, .bytes = "\x00\x00\x00\x04", .err = error.Corrupt },
        .{ .offset = 56, .bytes = "\x01\x00\x00\x01", .err = error.Corrupt },
    }) |case| {
        errdefer std.debug.print("offset {d}, bytes {x}\n", .{ case.offset, case.bytes });
        try testing.expectError(case.err, parsePatched(case.offset, case.bytes));
    }
}

test "header: the usable size must be at least 480" {
    // With 512-byte pages, up to 32 bytes can be reserved.
    var head = patched(16, "\x02\x00");
    head[20] = 32;
    try testing.expectEqual(480, (try parse(&head, sample_file_size)).usableSize());
    head[20] = 33;
    try testing.expectError(error.Corrupt, parse(&head, sample_file_size));
    // From the next page size on, any number of reserved bytes leaves enough.
    head = patched(16, "\x04\x00");
    head[20] = 255;
    try testing.expectEqual(769, (try parse(&head, sample_file_size)).usableSize());
}

test "header: every page size is accepted" {
    var size: u32 = 512;
    while (size <= 65536) : (size *= 2) {
        var head: [len]u8 = sample.*;
        std.mem.writeInt(u16, head[16..18], if (size == 65536) 1 else @intCast(size), .big);
        try testing.expectEqual(size, (try parse(&head, 10 * @as(u64, size))).page_size);
    }
}

test "header: a newer write version only makes the file read-only" {
    try testing.expect(!(try parsePatched(18, "\x02")).isReadOnly());
    try testing.expect((try parsePatched(18, "\x03")).isReadOnly());
    try testing.expect((try parsePatched(18, "\xff")).isReadOnly());
}

test "header: a file without tables has no schema format and no encoding" {
    var head = patched(44, zeros(4));
    @memcpy(head[56..60], zeros(4));
    const header = try parse(&head, sample_file_size);
    try testing.expectEqual(0, header.schema_format);
    try testing.expectEqual(null, header.text_encoding);
}

test "header: the schema format and the encoding can each be zero alone" {
    const no_format = try parsePatched(44, zeros(4));
    try testing.expectEqual(0, no_format.schema_format);
    try testing.expectEqual(.utf16be, no_format.text_encoding);
    const no_encoding = try parsePatched(56, zeros(4));
    try testing.expectEqual(4, no_encoding.schema_format);
    try testing.expectEqual(null, no_encoding.text_encoding);
}

test "header: auto_vacuum needs a largest root page" {
    try testing.expectEqual(.incremental, (try parsePatched(0, "")).autoVacuum());
    try testing.expectEqual(.full, (try parsePatched(64, "\x00\x00\x00\x00")).autoVacuum());
    try testing.expectEqual(.none, (try parsePatched(52, "\x00\x00\x00\x00")).autoVacuum());
}

test "header: the reserved area may hold anything" {
    try testing.expectEqual(try parse(sample, sample_file_size), try parsePatched(72, &@as([20]u8, @splat(0xff))));
}

test "header: the page count comes from the file size when the recorded one is not valid" {
    // The recorded count is 0.
    const zero = patched(28, "\x00\x00\x00\x00");
    try testing.expectEqual(10, (try parse(&zero, sample_file_size)).page_count);
    try testing.expectEqual(11, (try parse(&zero, sample_file_size + 1)).page_count);
    // Offsets 24 and 92 differ. The recorded count is not used, even if it is too large.
    const stale = patched(92, "\x01\x02\x03\x03");
    try testing.expectEqual(12, (try parse(&stale, 12 * 4096)).page_count);
    try testing.expectEqual(3, (try parse(&stale, 3 * 4096)).page_count);
    // While the recorded count is valid, it is kept even if the file is larger.
    try testing.expectEqual(10, (try parse(sample, 12 * 4096)).page_count);
    // Page numbers have 32 bits.
    const max_pages = std.math.maxInt(u32);
    try testing.expectEqual(max_pages, (try parse(&zero, max_pages * 4096)).page_count);
    try testing.expectError(error.Corrupt, parse(&zero, max_pages * 4096 + 1));
    try testing.expectError(error.Corrupt, parse(&zero, std.math.maxInt(u64)));
}

test "header: an empty file is not an error, and a short one is" {
    try testing.expectEqual(null, try readBytes("", null));
    for (1..len) |cut| {
        errdefer std.debug.print("{d} bytes\n", .{cut});
        const expected: ParseError = if (cut < magic.len) error.NotADatabase else error.Corrupt;
        try testing.expectError(expected, readBytes(sample[0..cut], null));
        try testing.expectError(error.NotADatabase, readBytes(zeros(len)[0..cut], null));
    }
}

test "header: salvaging only forgives a page count larger than the file" {
    const Case = struct { count: u8, page_count: u32, fits: bool };
    for ([_]Case{
        .{ .count = 0, .page_count = 10, .fits = true },
        .{ .count = 9, .page_count = 9, .fits = true },
        .{ .count = 10, .page_count = 10, .fits = true },
        .{ .count = 11, .page_count = 10, .fits = false },
    }) |case| {
        errdefer std.debug.print("{any}\n", .{case});
        const salvaged = try parseSalvaging(&patched(28, &.{ 0, 0, 0, case.count }), sample_file_size);
        try testing.expectEqual(case.fits, salvaged.page_count_fits);
        try testing.expectEqual(case.page_count, salvaged.header.page_count);
        try testing.expectEqual(4096, salvaged.header.page_size);
    }
    try testing.expectError(error.NotADatabase, parseSalvaging(&patched(0, "s"), sample_file_size));
    try testing.expectError(error.Corrupt, parseSalvaging(&patched(21, "\x41"), sample_file_size));
    try testing.expectError(error.Unsupported, parseSalvaging(&patched(19, "\x03"), sample_file_size));
}

test "header: any bytes give a header or an error" {
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    for (0..20_000) |_| {
        var head: [len]u8 = sample.*;
        for (0..random.intRangeAtMost(usize, 1, 4)) |_| {
            head[random.intRangeLessThan(usize, magic.len, len)] = random.int(u8);
        }
        const file_size = random.int(u64) >> random.int(u6);
        const header = parse(head[0..@intCast(@min(file_size, len))], file_size) catch continue;
        try testing.expect(header.usableSize() >= min_usable_size);
        try testing.expect(header.page_count > 0);
        try testing.expect(@as(u64, header.page_count - 1) * header.page_size < file_size);
    }
}

test "header: a failed read is reported" {
    const faults = try FaultStorage.runUntilSuccess(testing.allocator, .{}, {}, struct {
        fn run(_: void, fault: *FaultStorage) !void {
            _ = try readBytes(sample ++ zeros(sample_file_size - len), fault);
        }
    }.run);
    try testing.expectEqual(1, faults);
}
