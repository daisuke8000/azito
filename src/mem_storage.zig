//! A `Storage` that works in memory only. The same input always gives the same behavior.

const std = @import("std");
const Allocator = std.mem.Allocator;
const storage = @import("storage.zig");
const Storage = storage.Storage;
const Clock = storage.Clock;
const Error = Storage.Error;

/// A main file and its siblings. Contents stay after closing and can be read by opening again. Must
/// not be used from several threads at once.
pub const MemStorage = struct {
    gpa: Allocator,
    clock: Clock,
    random: std.Random,
    /// The files that have a name. The key is the suffix; the main file has the empty suffix.
    files: std.StringHashMapUnmanaged(*File) = .empty,

    const main_suffix = "";

    const File = struct {
        /// Set again on every open. While all handles are closed it may point to an old location,
        /// so it is not used.
        owner: *MemStorage,
        suffix: []const u8,
        content: std.ArrayList(u8) = .empty,
        open_count: usize = 0,
        /// Even after deletion, the content is kept while there are open handles.
        deleted: bool = false,

        fn destroy(file: *File, gpa: Allocator) void {
            file.content.deinit(gpa);
            gpa.free(file.suffix);
            gpa.destroy(file);
        }

        fn resize(file: *File, new_size: u64) Error!void {
            if (new_size > std.math.maxInt(isize)) return error.FileTooBig;
            const old_len = file.content.items.len;
            try file.content.resize(file.owner.gpa, @intCast(new_size));
            if (new_size > old_len) @memset(file.content.items[old_len..], 0);
        }
    };

    /// Creates an empty set without a main file.
    pub fn init(gpa: Allocator, clock: Clock, random: std.Random) MemStorage {
        return .{ .gpa = gpa, .clock = clock, .random = random };
    }

    /// Close all open handles first.
    pub fn deinit(self: *MemStorage) void {
        var it = self.files.valueIterator();
        while (it.next()) |file| file.*.destroy(self.gpa);
        self.files.deinit(self.gpa);
        self.* = undefined;
    }

    /// Opens the main file, creating it empty if there is none. `self` must not be moved while
    /// there are open handles. Once all of them are closed, it can be moved and opened again.
    pub fn open(self: *MemStorage) Error!Storage {
        return self.openFile(main_suffix, .{ .create = true });
    }

    fn openFile(self: *MemStorage, suffix: []const u8, options: Storage.OpenOptions) Error!Storage {
        const file = self.files.get(suffix) orelse file: {
            if (!options.create) return error.FileNotFound;
            break :file try self.createFile(suffix);
        };
        file.owner = self;
        file.open_count += 1;
        return .{ .ptr = file, .vtable = &vtable };
    }

    fn createFile(self: *MemStorage, suffix: []const u8) Error!*File {
        const name = try self.gpa.dupe(u8, suffix);
        errdefer self.gpa.free(name);
        const file = try self.gpa.create(File);
        errdefer self.gpa.destroy(file);
        file.* = .{ .owner = self, .suffix = name };
        try self.files.putNoClobber(self.gpa, name, file);
        return file;
    }

    const vtable: Storage.VTable = .{
        .close = close,
        .readAt = readAt,
        .writeAt = writeAt,
        .sync = sync,
        .truncate = truncate,
        .size = size,
        .siblingExists = siblingExists,
        .openSibling = openSibling,
        .deleteSibling = deleteSibling,
        .syncDir = syncDir,
        .lock = lock,
        .unlock = unlock,
        .isReserved = isReserved,
        .isByteLocked = isByteLocked,
        .now = now,
        .randomBytes = randomBytes,
    };

    fn fromPtr(ptr: *anyopaque) *File {
        return @ptrCast(@alignCast(ptr));
    }

    fn close(ptr: *anyopaque) void {
        const file = fromPtr(ptr);
        file.open_count -= 1;
        if (file.deleted and file.open_count == 0) file.destroy(file.owner.gpa);
    }

    fn readAt(ptr: *anyopaque, buffer: []u8, offset: u64) Error!usize {
        const content = fromPtr(ptr).content.items;
        if (offset >= content.len) return 0;
        const rest = content[@intCast(offset)..];
        const len = @min(buffer.len, rest.len);
        @memcpy(buffer[0..len], rest[0..len]);
        return len;
    }

    fn writeAt(ptr: *anyopaque, bytes: []const u8, offset: u64) Error!void {
        if (bytes.len == 0) return;
        const file = fromPtr(ptr);
        const end = std.math.add(u64, offset, bytes.len) catch return error.FileTooBig;
        if (end > file.content.items.len) try file.resize(end);
        @memcpy(file.content.items[@intCast(offset)..][0..bytes.len], bytes);
    }

    fn sync(_: *anyopaque, _: Storage.SyncKind) Error!void {}

    fn truncate(ptr: *anyopaque, new_size: u64) Error!void {
        return fromPtr(ptr).resize(new_size);
    }

    fn size(ptr: *anyopaque) Error!u64 {
        return fromPtr(ptr).content.items.len;
    }

    fn siblingExists(ptr: *anyopaque, suffix: []const u8) Error!bool {
        return fromPtr(ptr).owner.files.contains(suffix);
    }

    fn openSibling(ptr: *anyopaque, suffix: []const u8, options: Storage.OpenOptions) Error!Storage {
        return fromPtr(ptr).owner.openFile(suffix, options);
    }

    fn deleteSibling(ptr: *anyopaque, suffix: []const u8) Error!void {
        const owner = fromPtr(ptr).owner;
        const entry = owner.files.fetchRemove(suffix) orelse return error.FileNotFound;
        const file = entry.value;
        file.deleted = true;
        if (file.open_count == 0) file.destroy(owner.gpa);
    }

    fn syncDir(_: *anyopaque) Error!void {}

    // Locks exist in name only. They succeed without doing anything, and other processes are always
    // reported as holding no lock.
    fn lock(_: *anyopaque, _: Storage.LockLevel) Error!void {}

    fn unlock(_: *anyopaque, _: Storage.LockLevel) Error!void {}

    fn isReserved(_: *anyopaque) Error!bool {
        return false;
    }

    fn isByteLocked(_: *anyopaque, _: u31) Error!bool {
        return false;
    }

    fn now(ptr: *anyopaque) i64 {
        return fromPtr(ptr).owner.clock.now();
    }

    fn randomBytes(ptr: *anyopaque, buffer: []u8) void {
        fromPtr(ptr).owner.random.bytes(buffer);
    }
};

/// A clock that is advanced by hand.
pub const ManualClock = struct {
    now_ms: i64 = 0,

    /// The clock to pass to a `Storage` implementation. `self` must not be moved while it is in
    /// use.
    pub fn clock(self: *ManualClock) Clock {
        return .{ .ptr = self, .nowFn = now };
    }

    fn now(ptr: *anyopaque) i64 {
        const self: *ManualClock = @ptrCast(@alignCast(ptr));
        return self.now_ms;
    }
};

const testing = std.testing;

/// The set used in the tests, built with a fixed clock and a fixed random seed.
const Fixture = struct {
    clock: ManualClock,
    prng: std.Random.DefaultPrng,
    mem: MemStorage,

    pub fn init(self: *Fixture, gpa: Allocator, seed: u64) void {
        self.clock = .{ .now_ms = 1_000 };
        self.prng = .init(seed);
        self.mem = .init(gpa, self.clock.clock(), self.prng.random());
    }

    pub fn deinit(self: *Fixture) void {
        self.mem.deinit();
    }

    pub fn open(self: *Fixture) Error!Storage {
        return self.mem.open();
    }
};

test "storage: MemStorage passes the shared suite" {
    try @import("storage_suite.zig").run(Fixture);
}

test "storage: short read at EOF" {
    var fixture: Fixture = undefined;
    fixture.init(testing.allocator, 0);
    defer fixture.deinit();
    const file = try fixture.mem.open();
    defer file.close();

    var buffer: [8]u8 = undefined;
    try testing.expectEqual(0, try file.readAt(&buffer, 0));

    try file.writeAt("hello", 0);
    try testing.expectEqual(5, try file.readAt(&buffer, 0));
    try testing.expectEqualStrings("hello", buffer[0..5]);
    try testing.expectEqual(2, try file.readAt(&buffer, 3));
    try testing.expectEqualStrings("lo", buffer[0..2]);
    try testing.expectEqual(3, try file.readAt(buffer[0..3], 1));
    try testing.expectEqualStrings("ell", buffer[0..3]);

    try testing.expectEqual(0, try file.readAt(&buffer, 5));
    try testing.expectEqual(0, try file.readAt(&buffer, std.math.maxInt(u64)));
}

test "storage: holes read as zero" {
    var fixture: Fixture = undefined;
    fixture.init(testing.allocator, 0);
    defer fixture.deinit();
    const file = try fixture.mem.open();
    defer file.close();

    try file.writeAt("ab", 0);
    try file.writeAt("cd", 6);
    try testing.expectEqual(8, try file.size());
    var buffer: [8]u8 = undefined;
    try testing.expectEqual(8, try file.readAt(&buffer, 0));
    try testing.expectEqualSlices(u8, "ab\x00\x00\x00\x00cd", &buffer);

    // The old content must not come back in the truncated part.
    try file.truncate(1);
    try testing.expectEqual(1, try file.size());
    try file.writeAt("z", 7);
    try testing.expectEqual(8, try file.readAt(&buffer, 0));
    try testing.expectEqualSlices(u8, "a\x00\x00\x00\x00\x00\x00z", &buffer);

    try file.truncate(1);
    try file.truncate(4);
    try testing.expectEqual(4, try file.readAt(&buffer, 0));
    try testing.expectEqualSlices(u8, "a\x00\x00\x00", buffer[0..4]);
}

test "storage: sibling files" {
    var fixture: Fixture = undefined;
    fixture.init(testing.allocator, 0);
    defer fixture.deinit();
    const file = try fixture.mem.open();
    defer file.close();
    try file.writeAt("main", 0);

    try testing.expect(!try file.siblingExists("-journal"));
    try testing.expectError(error.FileNotFound, file.openSibling("-journal", .{}));
    try testing.expectError(error.FileNotFound, file.deleteSibling("-journal"));

    var buffer: [8]u8 = undefined;
    {
        const journal = try file.openSibling("-journal", .{ .create = true });
        defer journal.close();
        try journal.writeAt("journal", 0);
        try testing.expect(try journal.siblingExists("-journal"));
    }
    try testing.expect(try file.siblingExists("-journal"));
    try testing.expect(!try file.siblingExists("-wal"));
    try file.syncDir();

    // The content stays after closing. `create` does not erase existing content.
    {
        const journal = try file.openSibling("-journal", .{ .create = true });
        defer journal.close();
        try testing.expectEqual(7, try journal.readAt(&buffer, 0));
        try testing.expectEqualStrings("journal", buffer[0..7]);
    }

    try file.deleteSibling("-journal");
    try testing.expect(!try file.siblingExists("-journal"));
    try testing.expectEqual(4, try file.readAt(&buffer, 0));
    try testing.expectEqualStrings("main", buffer[0..4]);
}

test "storage: deleted sibling stays readable while open" {
    var fixture: Fixture = undefined;
    fixture.init(testing.allocator, 0);
    defer fixture.deinit();
    const file = try fixture.mem.open();
    defer file.close();

    const old = try file.openSibling("-wal", .{ .create = true });
    defer old.close();
    try old.writeAt("old", 0);
    try file.deleteSibling("-wal");

    const new = try file.openSibling("-wal", .{ .create = true });
    defer new.close();
    try testing.expectEqual(0, try new.size());
    var buffer: [3]u8 = undefined;
    try testing.expectEqual(3, try old.readAt(&buffer, 0));
    try testing.expectEqualStrings("old", &buffer);
}

test "storage: can be moved after every file is closed" {
    var clock: ManualClock = .{ .now_ms = 1_000 };
    var prng: std.Random.DefaultPrng = .init(0);
    var before: MemStorage = .init(testing.allocator, clock.clock(), prng.random());
    {
        errdefer before.deinit();
        const file = try before.open();
        defer file.close();
        try file.writeAt("main", 0);
        for ([_][]const u8{ "-journal", "-wal" }) |suffix| {
            const sibling = try file.openSibling(suffix, .{ .create = true });
            defer sibling.close();
            try sibling.writeAt("old", 0);
        }
    }

    var after = before;
    defer after.deinit();
    // Make any read through the old location crash.
    before = undefined;

    const file = try after.open();
    defer file.close();
    try file.writeAt("more", 4096);
    try testing.expectEqual(4100, try file.size());
    try testing.expectEqual(1_000, file.now());
    var buffer: [4]u8 = undefined;
    file.randomBytes(&buffer);

    // Sibling files can be deleted or cleaned up, whether they stayed closed or were opened again.
    try file.deleteSibling("-journal");
    try testing.expect(!try file.siblingExists("-journal"));
    const wal = try file.openSibling("-wal", .{});
    defer wal.close();
    try testing.expect(try wal.siblingExists("-wal"));
    try testing.expectEqual(3, try wal.readAt(&buffer, 0));
    try testing.expectEqualStrings("old", buffer[0..3]);
}

test "storage: invalid sibling suffixes are rejected" {
    var fixture: Fixture = undefined;
    fixture.init(testing.allocator, 0);
    defer fixture.deinit();
    const file = try fixture.mem.open();
    defer file.close();

    for ([_][]const u8{ "", "/x", "-a\\b", "-a\x00" }) |suffix| {
        try testing.expectError(error.InvalidSuffix, file.siblingExists(suffix));
        try testing.expectError(error.InvalidSuffix, file.openSibling(suffix, .{ .create = true }));
        try testing.expectError(error.InvalidSuffix, file.deleteSibling(suffix));
    }
}

test "storage: injected clock and random are deterministic" {
    var a: Fixture = undefined;
    a.init(testing.allocator, 42);
    defer a.deinit();
    var b: Fixture = undefined;
    b.init(testing.allocator, 42);
    defer b.deinit();
    const file_a = try a.mem.open();
    defer file_a.close();
    const file_b = try b.mem.open();
    defer file_b.close();

    // Compare the random bytes with a separate generator made from the same seed. If any other
    // source were mixed in, they would differ here.
    var expected_prng: std.Random.DefaultPrng = .init(42);
    for (0..4) |_| {
        var expected: [16]u8 = undefined;
        expected_prng.random().bytes(&expected);
        var bytes_a: [16]u8 = undefined;
        file_a.randomBytes(&bytes_a);
        var bytes_b: [16]u8 = undefined;
        file_b.randomBytes(&bytes_b);
        try testing.expectEqualSlices(u8, &expected, &bytes_a);
        try testing.expectEqualSlices(u8, &expected, &bytes_b);
    }

    // The clock advances only when the one passed in is advanced.
    try testing.expectEqual(1_000, file_a.now());
    try testing.expectEqual(1_000, file_a.now());
    a.clock.now_ms += 250;
    try testing.expectEqual(1_250, file_a.now());
    try testing.expectEqual(1_000, file_b.now());
}

test "storage: sync and locks succeed without doing anything" {
    var fixture: Fixture = undefined;
    fixture.init(testing.allocator, 0);
    defer fixture.deinit();
    const file = try fixture.mem.open();
    defer file.close();

    for (std.enums.values(Storage.SyncKind)) |kind| try file.sync(kind);
    for (std.enums.values(Storage.LockLevel)) |level| try file.lock(level);
    try testing.expect(!try file.isReserved());
    try file.unlock(.shared);
    try file.unlock(.none);
}

test "storage: oversized writes fail and leave the file unchanged" {
    var fixture: Fixture = undefined;
    fixture.init(testing.allocator, 0);
    defer fixture.deinit();
    const file = try fixture.mem.open();
    defer file.close();
    try file.writeAt("abc", 0);

    const max = std.math.maxInt(u64);
    try testing.expectError(error.FileTooBig, file.writeAt("xy", max));
    try testing.expectError(error.FileTooBig, file.writeAt("x", max - 1));
    try testing.expectError(error.FileTooBig, file.truncate(max));
    // An empty write does not extend the file.
    try file.writeAt("", 100);

    try testing.expectEqual(3, try file.size());
    var buffer: [4]u8 = undefined;
    try testing.expectEqual(3, try file.readAt(&buffer, 0));
    try testing.expectEqualStrings("abc", buffer[0..3]);
}

fn useEveryAllocation(gpa: Allocator) !void {
    var fixture: Fixture = undefined;
    fixture.init(gpa, 0);
    defer fixture.deinit();
    const file = try fixture.mem.open();
    defer file.close();
    try file.writeAt("main", 0);
    const journal = try file.openSibling("-journal", .{ .create = true });
    defer journal.close();
    try journal.writeAt("journal", 4096);
    try file.deleteSibling("-journal");
}

test "storage: allocation failures are reported without leaks" {
    try testing.checkAllAllocationFailures(testing.allocator, useEveryAllocation, .{});
}
