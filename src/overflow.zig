//! Reads content that does not fit in one page by following its overflow pages.
//!
//! An overflow page has the 4-byte number of the next page, followed by content of up to the usable
//! size minus 4 bytes. On the last page, the next page number is 0.

const std = @import("std");
const Allocator = std.mem.Allocator;
const FaultStorage = @import("fault_storage.zig").FaultStorage;
const Header = @import("header.zig").Header;
const mem_storage = @import("mem_storage.zig");
const Pager = @import("pager.zig").Pager;
const PagerError = @import("pager.zig").Error;
const Payload = @import("tree_page.zig").Payload;
const Storage = @import("storage.zig").Storage;
const testing = std.testing;

/// The number of bytes in the next page number.
pub const link_len = 4;

/// Broken lengths, chains, and ranges give `error.Corrupt`.
pub const Error = PagerError;

/// The whole content. Call `deinit` when done with it.
pub const Content = struct {
    bytes: []const u8,
    /// The allocated memory, only when the content was joined from overflow pages. If null, `bytes`
    /// points into the tree page.
    allocated: ?[]u8,

    /// `gpa` is the one passed to `readAll`.
    pub fn deinit(self: Content, gpa: Allocator) void {
        if (self.allocated) |bytes| gpa.free(bytes);
    }
};

/// Reads the content of one cell. The tree page is not copied, so keep it borrowed while this is in
/// use. It borrows one more page at a time, so the cache of the `Pager` needs room for one extra
/// page.
pub const PayloadReader = struct {
    pager: *Pager,
    payload: Payload,
    /// The length of the content that fits in one overflow page.
    chunk_len: u32,
    /// The number of overflow pages, worked out from the length of the content.
    page_count: u32,

    /// `usable_size` is the value of `Header.usableSize`. `payload` is what `TreePage.cell`
    /// returned. A length that cannot fit in the file is refused here. No page is read.
    pub fn init(pager: *Pager, usable_size: u32, payload: Payload) error{Corrupt}!PayloadReader {
        const chunk_len = usable_size - link_len;
        const spilled_len = payload.len - @as(u32, @intCast(payload.local.len));
        std.debug.assert((spilled_len > 0) == (payload.overflow_page != null));
        const page_count = std.math.divCeil(u32, spilled_len, chunk_len) catch unreachable; // Never divides by 0.
        // Page 1 is a tree page, so it is never an overflow page.
        if (page_count > pager.page_count - 1) return error.Corrupt;
        return .{ .pager = pager, .payload = payload, .chunk_len = chunk_len, .page_count = page_count };
    }

    /// Reads the whole content. If all of it is on the tree page, points there without copying.
    pub fn readAll(self: PayloadReader, gpa: Allocator) Error!Content {
        if (self.page_count == 0) return .{ .bytes = self.payload.local, .allocated = null };
        const bytes = try gpa.alloc(u8, self.payload.len);
        errdefer gpa.free(bytes);
        try self.readRange(bytes, 0);
        return .{ .bytes = bytes, .allocated = bytes };
    }

    /// Reads `buffer.len` bytes of the content from `offset`. A range that goes past the content
    /// gives `error.Corrupt`. Overflow pages are followed only to the end of the range, so damage
    /// beyond it is not noticed. On error, the content of `buffer` is undefined.
    pub fn readRange(self: PayloadReader, buffer: []u8, offset: u32) Error!void {
        var ranges = self.forward();
        return ranges.read(buffer, offset);
    }

    /// For reading several ranges in the order of the content.
    pub fn forward(self: PayloadReader) RangeReader {
        return .{ .source = self, .number = self.payload.overflow_page orelse 0 };
    }
};

/// Reads ranges of the content in their order, and follows the overflow pages only once for all of
/// them.
pub const RangeReader = struct {
    source: PayloadReader,
    /// The overflow page that was read last. Before that, the first one.
    number: u32,
    /// Which one in the chain it is, counting from 1.
    nth: u32 = 1,

    /// The same as `PayloadReader.readRange`, but `offset` must not be before the end of the range
    /// that was read last.
    pub fn read(self: *RangeReader, buffer: []u8, offset: u32) Error!void {
        const payload = self.source.payload;
        const chunk_len = self.source.chunk_len;
        if (offset > payload.len or buffer.len > payload.len - offset) return error.Corrupt;
        const local = payload.local;
        var rest = buffer;
        if (offset < local.len) {
            const len = @min(rest.len, local.len - offset);
            @memcpy(rest[0..len], local[offset..][0..len]);
            rest = rest[len..];
        }
        if (rest.len == 0) return;

        // The length of the overflowing part, from the current page on, that comes before the first
        // content needed.
        var skip = offset -| @as(u32, @intCast(local.len));
        skip -= (self.nth - 1) * chunk_len;
        // Even if the chain is a loop, this ends after a fixed number of pages.
        while (self.nth <= self.source.page_count) {
            if (self.number == 1) return error.Corrupt;
            const page = try self.source.pager.borrow(self.number);
            defer self.source.pager.release(page);
            const following = std.mem.readInt(u32, page.bytes[0..link_len], .big);
            if ((following == 0) != (self.nth == self.source.page_count)) return error.Corrupt;

            if (skip < chunk_len) {
                const chunk = page.bytes[link_len..][0..chunk_len][skip..];
                const len = @min(rest.len, chunk.len);
                @memcpy(rest[0..len], chunk[0..len]);
                rest = rest[len..];
                // The next range can start on this page too, so stay here.
                if (rest.len == 0) return;
                skip = 0;
            } else {
                skip -= chunk_len;
            }
            self.number = following;
            self.nth += 1;
        }
        unreachable; // The range is inside the content, so reading finishes by the last page.
    }
};

const test_page_size = 512;
const test_usable_size = 500;
const test_chunk_len = 496;
const test_local = "local part";

/// A file where every page except page 1 is an overflow page, and a `Pager` that reads it.
const Fixture = struct {
    clock: mem_storage.ManualClock,
    prng: std.Random.DefaultPrng,
    mem: mem_storage.MemStorage,
    /// Counts the reads, and makes one fail on request.
    fault: FaultStorage,
    file: Storage,
    pager: Pager,

    /// `links` has the next page numbers, starting from page 2. The read numbered `fail_read`
    /// fails.
    fn init(self: *Fixture, links: []const u32, fail_read: u64) !void {
        self.clock = .{};
        self.prng = .init(0);
        self.mem = .init(testing.allocator, self.clock.clock(), self.prng.random());
        errdefer self.mem.deinit();
        self.fault = .init(testing.allocator, .{ .n = fail_read, .options = .{ .op = .read } });
        const inner = try self.mem.open();
        {
            errdefer inner.close();
            try inner.truncate(test_page_size);
            for (links, 2..) |link, number| {
                try inner.writeAt(&pageBytes(@intCast(number), link), (number - 1) * test_page_size);
            }
            self.file = try self.fault.wrap(inner);
        }
        var header = std.mem.zeroes(Header);
        header.page_size = test_page_size;
        header.page_count = @intCast(links.len + 1);
        // Keep only one page, so that reading the same page again is counted too.
        self.pager = .init(testing.allocator, self.file, header, 1);
    }

    fn deinit(self: *Fixture) void {
        self.pager.deinit();
        self.file.close();
        self.mem.deinit();
    }

    fn reader(self: *Fixture, len: u32, first: u32) !PayloadReader {
        return .init(&self.pager, test_usable_size, .{ .len = len, .local = test_local, .overflow_page = first });
    }
};

/// An overflow page. The reserved bytes are filled with 0xee.
fn pageBytes(number: u32, link: u32) [test_page_size]u8 {
    var bytes: [test_page_size]u8 = @splat(0xee);
    std.mem.writeInt(u32, bytes[0..link_len], link, .big);
    for (bytes[link_len..test_usable_size], 0..) |*byte, i| byte.* = @truncate(i * 7 + number * 31);
    return bytes;
}

/// The first `len` bytes of the content made by joining the pages in `numbers` in order.
fn expectedContent(buffer: []u8, numbers: []const u32, len: usize) []const u8 {
    @memcpy(buffer[0..test_local.len], test_local);
    var end: usize = test_local.len;
    for (numbers) |number| {
        @memcpy(buffer[end..][0..test_chunk_len], pageBytes(number, 0)[link_len..test_usable_size]);
        end += test_chunk_len;
    }
    return buffer[0..len];
}

const no_failure = std.math.maxInt(u64);

/// 2 → 5 → 3 → end. Page 4 belongs to another chain.
const chain_links = [_]u32{ 5, 0, 0, 3 };
const chain = [_]u32{ 2, 5, 3 };
const chain_capacity = test_local.len + chain.len * test_chunk_len;

test "overflow: a payload that fits in its page is shown without a copy" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{0}, no_failure);
    defer fixture.deinit();
    for ([_][]const u8{ "", test_local }) |local| {
        const reader: PayloadReader = try .init(&fixture.pager, test_usable_size, .{
            .len = @intCast(local.len),
            .local = local,
            .overflow_page = null,
        });
        const content = try reader.readAll(testing.failing_allocator);
        defer content.deinit(testing.failing_allocator);
        try testing.expectEqual(local.ptr, content.bytes.ptr);
        try testing.expectEqual(local.len, content.bytes.len);
        var buffer: [test_local.len + 1]u8 = undefined;
        try reader.readRange(buffer[0..local.len], 0);
        try testing.expectEqualStrings(local, buffer[0..local.len]);
        try testing.expectError(error.Corrupt, reader.readRange(buffer[0 .. local.len + 1], 0));
    }
    try testing.expectEqual(0, fixture.fault.count);
}

test "overflow: the whole payload is joined, whether the last page is full or not" {
    var fixture: Fixture = undefined;
    try fixture.init(&chain_links, no_failure);
    defer fixture.deinit();
    var buffer: [chain_capacity]u8 = undefined;
    const before_last = chain_capacity - test_chunk_len;
    for ([_]u32{ before_last + 1, before_last + 200, chain_capacity - 1, chain_capacity }) |len| {
        const content = try (try fixture.reader(len, 2)).readAll(testing.allocator);
        defer content.deinit(testing.allocator);
        try testing.expectEqualSlices(u8, expectedContent(&buffer, &chain, len), content.bytes);
    }
}

test "overflow: a range is read with only the pages up to its end" {
    var fixture: Fixture = undefined;
    try fixture.init(&chain_links, no_failure);
    defer fixture.deinit();
    const len = chain_capacity - 100;
    const reader = try fixture.reader(len, 2);
    var expected_buffer: [chain_capacity]u8 = undefined;
    const expected = expectedContent(&expected_buffer, &chain, len);
    const first = test_local.len;
    const edges = [_]u32{
        0,                          1,
        first - 1,                  first,
        first + 1,                  first + test_chunk_len - 1,
        first + test_chunk_len,     first + test_chunk_len + 1,
        first + 2 * test_chunk_len, first + 2 * test_chunk_len + 1,
        len - 1,                    len,
    };
    for (edges, 0..) |start, i| {
        for (edges[i..]) |end| {
            errdefer std.debug.print("range {d} to {d}\n", .{ start, end });
            var buffer: [chain_capacity]u8 = undefined;
            const before = fixture.fault.count;
            try reader.readRange(buffer[0 .. end - start], start);
            try testing.expectEqualSlices(u8, expected[start..end], buffer[0 .. end - start]);
            const needed = if (start == end) 0 else std.math.divCeil(usize, end -| first, test_chunk_len) catch unreachable;
            try testing.expect(fixture.fault.count - before <= needed);
        }
    }
}

test "overflow: ranges in the order of the content follow the chain only once" {
    var fixture: Fixture = undefined;
    try fixture.init(&chain_links, no_failure);
    defer fixture.deinit();
    const len = chain_capacity - 100;
    var expected_buffer: [chain_capacity]u8 = undefined;
    const expected = expectedContent(&expected_buffer, &chain, len);
    // Every step from one that stays on a page to one that skips the page in the middle.
    for ([_]u32{ 1, 7, test_local.len, 200, test_chunk_len, 700, len }) |step| {
        for ([_]u32{ 0, 1, 90, test_chunk_len + 1 }) |gap| {
            errdefer std.debug.print("ranges of {d} with {d} between them\n", .{ step, gap });
            const before = fixture.fault.count;
            var ranges = (try fixture.reader(len, 2)).forward();
            var offset: u32 = 0;
            while (offset < len) : (offset += step + gap) {
                var buffer: [chain_capacity]u8 = undefined;
                const part = expected[offset..][0..@min(step, len - offset)];
                try ranges.read(buffer[0..part.len], offset);
                try testing.expectEqualSlices(u8, part, buffer[0..part.len]);
            }
            // An empty range at the end needs no page.
            try ranges.read(&.{}, len);
            try testing.expect(fixture.fault.count - before <= chain.len);
        }
    }
}

test "overflow: a range outside the payload is corrupt" {
    var fixture: Fixture = undefined;
    try fixture.init(&chain_links, no_failure);
    defer fixture.deinit();
    const len = chain_capacity - 100;
    const reader = try fixture.reader(len, 2);
    var buffer: [chain_capacity]u8 = undefined;
    const Case = struct { offset: u32, len: usize };
    for ([_]Case{
        .{ .offset = 0, .len = len + 1 },
        .{ .offset = len - 1, .len = 2 },
        .{ .offset = len, .len = 1 },
        .{ .offset = len + 1, .len = 0 },
        .{ .offset = std.math.maxInt(u32), .len = 1 },
    }) |case| {
        errdefer std.debug.print("{any}\n", .{case});
        try testing.expectError(error.Corrupt, reader.readRange(buffer[0..case.len], case.offset));
    }
    try testing.expectEqual(0, fixture.fault.count);
}

test "overflow: a length that cannot fit in the file is refused before any memory or page is taken" {
    var fixture: Fixture = undefined;
    try fixture.init(&chain_links, no_failure);
    defer fixture.deinit();
    // A length that exactly fits in the 4 pages other than page 1.
    const most = test_local.len + 4 * test_chunk_len;
    _ = try fixture.reader(most, 2);
    for ([_]u32{ most + 1, std.math.maxInt(i32), std.math.maxInt(u32) }) |len| {
        try testing.expectError(error.Corrupt, fixture.reader(len, 2));
    }
    try testing.expectEqual(0, fixture.fault.count);
}

test "overflow: every way to link four pages ends with the right bytes or an error" {
    // 0, page 1, the four pages, and a page outside the file.
    const link_choices = 7;
    var sound: usize = 0;
    var looped: usize = 0;
    var short: usize = 0;
    var long: usize = 0;
    for (0..link_choices * link_choices * link_choices * link_choices) |code| {
        var links: [4]u32 = undefined;
        var digits = code;
        for (&links) |*link| {
            link.* = @intCast(digits % link_choices);
            digits /= link_choices;
        }
        var fixture: Fixture = undefined;
        try fixture.init(&links, no_failure);
        defer fixture.deinit();
        for (0..link_choices) |first| {
            // The chain that can be followed from the first number. In a loop, it is longer than 4.
            var numbers: [5]u32 = undefined;
            var count: usize = 0;
            var next: u32 = @intCast(first);
            while (next >= 2 and next <= 5 and count < numbers.len) : (count += 1) {
                numbers[count] = next;
                next = links[next - 2];
            }
            for (1..5) |wanted| {
                errdefer std.debug.print("links {any}, first {d}, pages {d}\n", .{ links, first, wanted });
                const len: u32 = @intCast(test_local.len + wanted * test_chunk_len - 5);
                const before = fixture.fault.count;
                const result = (try fixture.reader(len, @intCast(first))).readAll(testing.allocator);
                if (count == wanted and next == 0) {
                    const content = try result;
                    defer content.deinit(testing.allocator);
                    var buffer: [test_local.len + 4 * test_chunk_len]u8 = undefined;
                    try testing.expectEqualSlices(u8, expectedContent(&buffer, numbers[0..count], len), content.bytes);
                    sound += 1;
                } else {
                    try testing.expectError(error.Corrupt, result);
                    if (count == numbers.len) looped += 1 else if (count < wanted) short += 1 else long += 1;
                }
                try testing.expect(fixture.fault.count - before <= wanted);
            }
        }
    }
    for ([_]usize{ sound, looped, short, long }) |count| try testing.expect(count > 100);
}

test "overflow: a loop as long as the file takes no more memory than the file" {
    var links: [200]u32 = undefined;
    for (&links, 0..) |*link, i| link.* = @intCast((i + 1) % links.len + 2);
    var fixture: Fixture = undefined;
    try fixture.init(&links, no_failure);
    defer fixture.deinit();
    var counting: std.testing.FailingAllocator = .init(testing.allocator, .{});
    const reader = try fixture.reader(test_local.len + links.len * test_chunk_len, 2);
    try testing.expectError(error.Corrupt, reader.readAll(counting.allocator()));
    try testing.expectEqual(1, counting.allocations);
    try testing.expect(counting.allocated_bytes <= (links.len + 1) * test_page_size);
    try testing.expectEqual(links.len, fixture.fault.count);
}

test "overflow: failed reads and running out of memory are reported, and the next read works" {
    var buffer: [chain_capacity]u8 = undefined;
    const expected = expectedContent(&buffer, &chain, chain_capacity);
    for (1..chain.len + 1) |fail_read| {
        var fixture: Fixture = undefined;
        try fixture.init(&chain_links, fail_read);
        defer fixture.deinit();
        const reader = try fixture.reader(chain_capacity, 2);
        try testing.expectError(error.OutOfMemory, reader.readAll(testing.failing_allocator));
        try testing.expectEqual(0, fixture.fault.count);
        try testing.expectError(error.InputOutput, reader.readAll(testing.allocator));
        const content = try reader.readAll(testing.allocator);
        defer content.deinit(testing.allocator);
        try testing.expectEqualSlices(u8, expected, content.bytes);
    }
}
