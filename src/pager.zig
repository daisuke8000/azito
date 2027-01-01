//! Reads the pages of a database file, borrowing them by number. Pages that were read stay in a
//! cache of limited size.
//!
//! Only the main file is read. The caller takes the locks and checks `-journal` and `-wal`
//! beforehand with `read_start`. Changes made by other connections are not noticed, so the caller
//! reports them with `forget`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const DoublyLinkedList = std.DoublyLinkedList;
const FaultStorage = @import("fault_storage.zig").FaultStorage;
const Header = @import("header.zig").Header;
const header_len = @import("header.zig").len;
const mem_storage = @import("mem_storage.zig");
const Storage = @import("storage.zig").Storage;
const testing = std.testing;

/// The page that contains this offset is reserved for locks and has no content.
pub const lock_offset = 1 << 30;

/// The errors of borrowing a page.
pub const Error = Storage.Error || error{
    /// The page number is not in the file, or is that of the lock page, or the page is cut short.
    Corrupt,
    /// Every page in the cache is borrowed, so none can be replaced.
    CacheFull,
};

/// A borrowed page. It can be used until it is returned with `Pager.release`.
pub const Page = struct {
    /// Counts from 1.
    number: u32,
    /// The whole page. Its length is the page size.
    bytes: []const u8,

    /// The offset in `bytes` where the header of the tree page starts. On page 1, it comes after
    /// the file header.
    pub fn treeHeaderOffset(self: Page) usize {
        return if (self.number == 1) header_len else 0;
    }
};

/// Must not be used from several threads at once.
pub const Pager = struct {
    gpa: Allocator,
    file: Storage,
    page_size: u32,
    page_count: u32,
    /// The maximum number of pages kept in the cache.
    capacity: usize,
    /// The pages in the cache, keyed by page number.
    frames: std.array_hash_map.Auto(u32, *Frame) = .empty,
    /// Those of `frames` that are not borrowed. The first one has been unused the longest.
    idle: DoublyLinkedList = .{},
    /// How many times a page was read from the file so far, also if that failed. One that was still in the cache does not count.
    read_count: u64 = 0,

    const Frame = struct {
        number: u32,
        /// How many times it is borrowed. It is in `idle` only when this is 0.
        borrows: usize,
        node: DoublyLinkedList.Node = .{},
        bytes: []u8,
    };

    /// `header` is the header of `file`. `capacity` is at least 1. The caller closes `file` after
    /// `deinit`.
    pub fn init(gpa: Allocator, file: Storage, header: Header, capacity: usize) Pager {
        std.debug.assert(capacity > 0);
        return .{
            .gpa = gpa,
            .file = file,
            .page_size = header.page_size,
            .page_count = header.page_count,
            .capacity = capacity,
        };
    }

    /// Return every borrowed page first.
    pub fn deinit(self: *Pager) void {
        for (self.frames.values()) |frame| {
            std.debug.assert(frame.borrows == 0);
            self.destroyFrame(frame);
        }
        self.frames.deinit(self.gpa);
        self.* = undefined;
    }

    /// Discards all the kept pages and sets the page count to `page_count`. Call it after another
    /// connection has changed the content. Return every borrowed page first.
    pub fn forget(self: *Pager, page_count: u32) void {
        for (self.frames.values()) |frame| {
            std.debug.assert(frame.borrows == 0);
            self.destroyFrame(frame);
        }
        self.frames.clearRetainingCapacity();
        self.idle = .{};
        self.page_count = page_count;
    }

    /// Borrows a page. The same page may be borrowed more than once; call `release` once for each
    /// borrow.
    pub fn borrow(self: *Pager, number: u32) Error!Page {
        if (number == 0 or number > self.page_count) return error.Corrupt;
        // The page size divides `lock_offset` evenly, so the lock page starts exactly there.
        const offset = @as(u64, number - 1) * self.page_size;
        if (offset == lock_offset) return error.Corrupt;

        if (self.frames.get(number)) |frame| {
            if (frame.borrows == 0) self.idle.remove(&frame.node);
            frame.borrows += 1;
            return .{ .number = number, .bytes = frame.bytes };
        }

        const frame = try self.takeFrame();
        // If the read fails, do not keep a frame with undefined content.
        errdefer self.destroyFrame(frame);
        self.read_count += 1;
        const read_len = try self.file.readAt(frame.bytes, offset);
        if (read_len < frame.bytes.len) return error.Corrupt;
        frame.number = number;
        frame.borrows = 1;
        self.frames.putAssumeCapacityNoClobber(number, frame);
        return .{ .number = number, .bytes = frame.bytes };
    }

    /// Returns a borrowed page. `page.bytes` cannot be used afterwards.
    pub fn release(self: *Pager, page: Page) void {
        const frame = self.frames.get(page.number).?;
        std.debug.assert(frame.borrows > 0);
        frame.borrows -= 1;
        if (frame.borrows == 0) self.idle.append(&frame.node);
    }

    /// Prepares a frame to read a new page into. If the cache is full, evicts the page that has
    /// been unused the longest. The returned frame is not in `frames`, but there is room to add it.
    fn takeFrame(self: *Pager) Error!*Frame {
        if (self.frames.count() >= self.capacity) {
            const node = self.idle.popFirst() orelse return error.CacheFull;
            const frame: *Frame = @fieldParentPtr("node", node);
            std.debug.assert(self.frames.swapRemove(frame.number));
            return frame;
        }
        try self.frames.ensureUnusedCapacity(self.gpa, 1);
        const frame = try self.gpa.create(Frame);
        errdefer self.gpa.destroy(frame);
        frame.* = .{ .number = 0, .borrows = 0, .bytes = try self.gpa.alloc(u8, self.page_size) };
        return frame;
    }

    fn destroyFrame(self: *Pager, frame: *Frame) void {
        self.gpa.free(frame.bytes);
        self.gpa.destroy(frame);
    }
};

const test_page_size = 512;

/// A header where only the values that `Pager` uses are meaningful.
fn testHeader(page_size: u32, page_count: u32) Header {
    var header = std.mem.zeroes(Header);
    header.page_size = page_size;
    header.page_count = page_count;
    return header;
}

/// A file where every byte equals its page number, and a `Pager` that reads it.
const Fixture = struct {
    clock: mem_storage.ManualClock,
    prng: std.Random.DefaultPrng,
    mem: mem_storage.MemStorage,
    /// Counts the reads, and makes one fail on request.
    fault: FaultStorage,
    file: Storage,
    pager: Pager,

    const Options = struct {
        gpa: Allocator = testing.allocator,
        capacity: usize,
        page_count: u32 = 5,
        /// The number of bytes to cut from the end of the file.
        cut: usize = 0,
        /// Which read to make fail.
        fail_read: u64 = std.math.maxInt(u64),
    };

    fn init(self: *Fixture, options: Options) !void {
        self.clock = .{};
        self.prng = .init(0);
        self.mem = .init(testing.allocator, self.clock.clock(), self.prng.random());
        errdefer self.mem.deinit();
        self.fault = .init(testing.allocator, .{ .n = options.fail_read, .options = .{ .op = .read } });
        const inner = try self.mem.open();
        {
            errdefer inner.close();
            for (0..options.page_count) |i| {
                const bytes: [test_page_size]u8 = @splat(@intCast(i + 1));
                try inner.writeAt(&bytes, i * test_page_size);
            }
            try inner.truncate(options.page_count * test_page_size - options.cut);
            self.file = try self.fault.wrap(inner);
        }
        self.pager = .init(options.gpa, self.file, testHeader(test_page_size, options.page_count), options.capacity);
    }

    fn deinit(self: *Fixture) void {
        self.pager.deinit();
        self.file.close();
        self.mem.deinit();
    }

    fn borrow(self: *Fixture, number: u32) !Page {
        const page = try self.pager.borrow(number);
        errdefer self.pager.release(page);
        try expectPage(page, number);
        return page;
    }

    /// Borrows a page and returns it right away. The result is true if it was read from the file,
    /// and false if it was in the cache.
    fn visit(self: *Fixture, number: u32) !bool {
        const before = self.fault.count;
        self.pager.release(try self.borrow(number));
        try testing.expectEqual(self.fault.count, self.pager.read_count);
        return self.fault.count != before;
    }
};

fn expectPage(page: Page, number: u32) !void {
    try testing.expectEqual(number, page.number);
    const expected: [test_page_size]u8 = @splat(@intCast(number));
    try testing.expectEqualSlices(u8, &expected, page.bytes);
}

test "pager: a borrowed page keeps its bytes while other pages are read" {
    var fixture: Fixture = undefined;
    try fixture.init(.{ .capacity = 2 });
    defer fixture.deinit();
    const held = try fixture.borrow(3);
    defer fixture.pager.release(held);
    for (0..3) |_| {
        for ([_]u32{ 1, 2, 4, 5 }) |number| {
            try testing.expect(try fixture.visit(number));
            try expectPage(held, 3);
        }
    }
    try testing.expect(!try fixture.visit(3));
}

test "pager: a page borrowed twice stays until both are released" {
    var fixture: Fixture = undefined;
    try fixture.init(.{ .capacity = 1 });
    defer fixture.deinit();
    const first = try fixture.borrow(1);
    const second = try fixture.borrow(1);
    try testing.expectEqual(1, fixture.fault.count);
    fixture.pager.release(first);
    try testing.expectError(error.CacheFull, fixture.pager.borrow(2));
    try expectPage(second, 1);
    fixture.pager.release(second);
    try testing.expect(try fixture.visit(2));
}

test "pager: borrowing fails when every page in the cache is borrowed" {
    var fixture: Fixture = undefined;
    try fixture.init(.{ .capacity = 2 });
    defer fixture.deinit();
    const first = try fixture.borrow(1);
    defer fixture.pager.release(first);
    {
        const second = try fixture.borrow(2);
        defer fixture.pager.release(second);
        try testing.expectError(error.CacheFull, fixture.pager.borrow(3));
        try expectPage(first, 1);
        try expectPage(second, 2);
        // Pages in the cache can still be borrowed.
        try testing.expect(!try fixture.visit(2));
    }
    try testing.expect(try fixture.visit(3));
}

test "pager: the least recently used page is replaced first" {
    var fixture: Fixture = undefined;
    try fixture.init(.{ .capacity = 3 });
    defer fixture.deinit();
    for ([_]u32{ 1, 2, 3 }) |number| try testing.expect(try fixture.visit(number));
    // Page 1 was used again, so the oldest is page 2.
    try testing.expect(!try fixture.visit(1));
    try testing.expect(try fixture.visit(4));
    for ([_]u32{ 3, 1, 4 }) |number| try testing.expect(!try fixture.visit(number));
    try testing.expect(try fixture.visit(2));
    try testing.expect(try fixture.visit(3));
}

test "pager: a number outside the file is corrupt" {
    var fixture: Fixture = undefined;
    try fixture.init(.{ .capacity = 1 });
    defer fixture.deinit();
    for ([_]u32{ 0, 6, 7, std.math.maxInt(u32) }) |number| {
        try testing.expectError(error.Corrupt, fixture.pager.borrow(number));
    }
    try testing.expectEqual(0, fixture.fault.count);
    try testing.expect(try fixture.visit(5));
}

test "pager: a page cut short is corrupt" {
    // One byte missing, only one byte left, and nothing left.
    for ([_]usize{ 1, test_page_size - 1, test_page_size }) |cut| {
        var fixture: Fixture = undefined;
        try fixture.init(.{ .capacity = 1, .cut = cut });
        defer fixture.deinit();
        try testing.expect(try fixture.visit(4));
        // The second attempt must not return something left in the cache either.
        for (0..2) |_| try testing.expectError(error.Corrupt, fixture.pager.borrow(5));
        try testing.expect(try fixture.visit(4));
    }
}

test "pager: only the first page has the file header before the tree header" {
    var fixture: Fixture = undefined;
    try fixture.init(.{ .capacity = 2 });
    defer fixture.deinit();
    for ([_]u32{ 1, 2, 5 }, [_]usize{ 100, 0, 0 }) |number, offset| {
        const page = try fixture.borrow(number);
        defer fixture.pager.release(page);
        try testing.expectEqual(offset, page.treeHeaderOffset());
    }
}

/// A file without an end. The read offset is written into the first 8 bytes of the content.
const endless_vtable: Storage.VTable = vtable: {
    var vtable: Storage.VTable = undefined;
    vtable.readAt = struct {
        fn readAt(_: *anyopaque, buffer: []u8, offset: u64) Storage.Error!usize {
            @memset(buffer, 0);
            std.mem.writeInt(u64, buffer[0..8], offset, .big);
            return buffer.len;
        }
    }.readAt;
    break :vtable vtable;
};

test "pager: every page size skips the lock page and reads far pages from the right offset" {
    var page_size: u32 = 512;
    while (page_size <= 65536) : (page_size *= 2) {
        errdefer std.debug.print("page size {d}\n", .{page_size});
        const max = std.math.maxInt(u32);
        const file: Storage = .{ .ptr = undefined, .vtable = &endless_vtable };
        var pager: Pager = .init(testing.allocator, file, testHeader(page_size, max), 1);
        defer pager.deinit();

        const lock_page: u32 = @intCast(1073741824 / page_size + 1);
        try testing.expectError(error.Corrupt, pager.borrow(lock_page));
        for ([_]u32{ lock_page - 1, lock_page + 1, max }) |number| {
            const page = try pager.borrow(number);
            defer pager.release(page);
            try testing.expectEqual(page_size, page.bytes.len);
            const expected = (@as(u64, number) - 1) * page_size;
            try testing.expectEqual(expected, std.mem.readInt(u64, page.bytes[0..8], .big));
        }
    }
}

test "pager: a failed read is reported and the next one gives the page" {
    // With free room in the cache, and with another page evicted for the read.
    for ([_]usize{ 1, 2, 5 }) |capacity| {
        for (1..6) |fail_read| {
            errdefer std.debug.print("capacity {d}, read {d}\n", .{ capacity, fail_read });
            var fixture: Fixture = undefined;
            try fixture.init(.{ .capacity = capacity, .fail_read = fail_read });
            defer fixture.deinit();
            for (1..6) |i| {
                const number: u32 = @intCast(i);
                if (i == fail_read) try testing.expectError(error.InputOutput, fixture.pager.borrow(number));
                try testing.expect(try fixture.visit(number));
            }
            try testing.expectEqual(1, fixture.fault.injected);
            for (1..6) |i| _ = try fixture.visit(@intCast(i));
        }
    }
}

test "pager: running out of memory is reported and the next borrow gives the page" {
    var index: usize = 0;
    while (true) : (index += 1) {
        var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = index });
        var fixture: Fixture = undefined;
        try fixture.init(.{ .gpa = failing.allocator(), .capacity = 2 });
        defer fixture.deinit();
        for (1..6) |i| {
            const number: u32 = @intCast(i);
            const page = fixture.pager.borrow(number) catch |err| page: {
                try testing.expectEqual(error.OutOfMemory, err);
                failing.fail_index = std.math.maxInt(usize);
                break :page try fixture.pager.borrow(number);
            };
            defer fixture.pager.release(page);
            try expectPage(page, number);
        }
        if (!failing.has_induced_failure) break;
    }
    try testing.expect(index > 0);
}
