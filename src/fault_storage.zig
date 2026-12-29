//! Wraps a `Storage` and makes chosen operations fail. Used to test that nothing breaks wherever a
//! failure happens.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Storage = @import("storage.zig").Storage;
const Error = Storage.Error;

/// Counts operations across all wrapped handles. A failure is returned as `error.InputOutput`. Must
/// not be used from several threads at once.
pub const FaultStorage = struct {
    gpa: Allocator,
    fault: Fault,
    /// The number of operations counted, including the ones made to fail.
    count: u64 = 0,
    /// The number of operations made to fail.
    injected: u64 = 0,

    /// The operations that are counted. All others pass through uncounted.
    pub const Op = enum {
        read,
        write,
        /// `sync` and `syncDir`.
        sync,
        truncate,
        delete,
    };

    /// Whether failures continue.
    pub const Mode = enum {
        /// Only the n-th operation fails.
        once,
        /// Every operation from the n-th on fails.
        persistent,
    };

    /// Which operations fail, and how.
    pub const Options = struct {
        /// Counts only this kind of operation. When null, all five kinds are counted together.
        op: ?Op = null,
        mode: Mode = .once,
        /// The length that a failing write leaves behind. If it is not less than the requested
        /// length, one byte less than requested is written. With 0, nothing is written.
        short_write: usize = 0,
    };

    /// A failure to inject.
    pub const Fault = struct {
        /// Which operation fails, counting from 1.
        n: u64,
        options: Options = .{},
    };

    const File = struct {
        owner: *FaultStorage,
        inner: Storage,
    };

    /// Sets up `fault`. Use `wrap` to wrap a handle.
    pub fn init(gpa: Allocator, fault: Fault) FaultStorage {
        std.debug.assert(fault.n > 0);
        return .{ .gpa = gpa, .fault = fault };
    }

    /// Wraps `inner`. On success, closing the returned handle also closes `inner`. Sibling files
    /// opened from the returned handle are wrapped too and share the same count. `self` must not be
    /// moved while there are open handles.
    pub fn wrap(self: *FaultStorage, inner: Storage) Error!Storage {
        const file = try self.gpa.create(File);
        file.* = .{ .owner = self, .inner = inner };
        return .{ .ptr = file, .vtable = &vtable };
    }

    /// Repeats `process(context, &fault_storage)` with n = 1, 2, ... until it succeeds. Returns the
    /// number of failures caused.
    ///
    /// `process` must set up the same starting state by itself every time, and return the injected
    /// failure as it is. Any error other than the injected failure stops the loop and is returned.
    /// If `process` succeeds although a failure was injected, returns `error.FaultSwallowed`.
    pub fn runUntilSuccess(
        gpa: Allocator,
        options: Options,
        context: anytype,
        comptime process: anytype,
    ) anyerror!u64 {
        var n: u64 = 1;
        while (true) : (n += 1) {
            var self: FaultStorage = .init(gpa, .{ .n = n, .options = options });
            const result: anyerror!void = process(context, &self);
            if (result) |_| {
                if (self.injected != 0) return error.FaultSwallowed;
                return n - 1;
            } else |err| {
                if (err != error.InputOutput or self.injected == 0) return err;
            }
        }
    }

    /// Counts one operation. Returns true if it must fail.
    fn shouldFail(self: *FaultStorage, op: Op) bool {
        if (self.fault.options.op) |only| {
            if (op != only) return false;
        }
        self.count += 1;
        const fail = switch (self.fault.options.mode) {
            .once => self.count == self.fault.n,
            .persistent => self.count >= self.fault.n,
        };
        if (fail) self.injected += 1;
        return fail;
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
        file.inner.close();
        file.owner.gpa.destroy(file);
    }

    fn readAt(ptr: *anyopaque, buffer: []u8, offset: u64) Error!usize {
        const file = fromPtr(ptr);
        if (file.owner.shouldFail(.read)) return error.InputOutput;
        return file.inner.readAt(buffer, offset);
    }

    fn writeAt(ptr: *anyopaque, bytes: []const u8, offset: u64) Error!void {
        const file = fromPtr(ptr);
        if (file.owner.shouldFail(.write)) {
            const kept = @min(file.owner.fault.options.short_write, bytes.len -| 1);
            if (kept > 0) try file.inner.writeAt(bytes[0..kept], offset);
            return error.InputOutput;
        }
        return file.inner.writeAt(bytes, offset);
    }

    fn sync(ptr: *anyopaque, kind: Storage.SyncKind) Error!void {
        const file = fromPtr(ptr);
        if (file.owner.shouldFail(.sync)) return error.InputOutput;
        return file.inner.sync(kind);
    }

    fn truncate(ptr: *anyopaque, new_size: u64) Error!void {
        const file = fromPtr(ptr);
        if (file.owner.shouldFail(.truncate)) return error.InputOutput;
        return file.inner.truncate(new_size);
    }

    fn size(ptr: *anyopaque) Error!u64 {
        return fromPtr(ptr).inner.size();
    }

    fn siblingExists(ptr: *anyopaque, suffix: []const u8) Error!bool {
        return fromPtr(ptr).inner.siblingExists(suffix);
    }

    fn openSibling(ptr: *anyopaque, suffix: []const u8, options: Storage.OpenOptions) Error!Storage {
        const file = fromPtr(ptr);
        // Allocate first, so that running out of memory does not leave a newly created sibling file
        // behind.
        const sibling = try file.owner.gpa.create(File);
        errdefer file.owner.gpa.destroy(sibling);
        sibling.* = .{ .owner = file.owner, .inner = try file.inner.openSibling(suffix, options) };
        return .{ .ptr = sibling, .vtable = &vtable };
    }

    fn deleteSibling(ptr: *anyopaque, suffix: []const u8) Error!void {
        const file = fromPtr(ptr);
        if (file.owner.shouldFail(.delete)) return error.InputOutput;
        return file.inner.deleteSibling(suffix);
    }

    fn syncDir(ptr: *anyopaque) Error!void {
        const file = fromPtr(ptr);
        if (file.owner.shouldFail(.sync)) return error.InputOutput;
        return file.inner.syncDir();
    }

    fn lock(ptr: *anyopaque, level: Storage.LockLevel) Error!void {
        return fromPtr(ptr).inner.lock(level);
    }

    fn unlock(ptr: *anyopaque, level: Storage.LockLevel) Error!void {
        return fromPtr(ptr).inner.unlock(level);
    }

    fn isReserved(ptr: *anyopaque) Error!bool {
        return fromPtr(ptr).inner.isReserved();
    }

    fn isByteLocked(ptr: *anyopaque, offset: u31) Error!bool {
        return fromPtr(ptr).inner.isByteLocked(offset);
    }

    fn now(ptr: *anyopaque) i64 {
        return fromPtr(ptr).inner.now();
    }

    fn randomBytes(ptr: *anyopaque, buffer: []u8) void {
        fromPtr(ptr).inner.randomBytes(buffer);
    }
};

const testing = std.testing;
const mem_storage = @import("mem_storage.zig");

/// A wrapped handle, and a handle that checks the content without going through the faults.
const Fixture = struct {
    clock: mem_storage.ManualClock,
    prng: std.Random.DefaultPrng,
    mem: mem_storage.MemStorage,
    /// The handle that is not wrapped.
    raw: Storage,
    /// The wrapped handle.
    file: Storage,

    const initial = "0123456789";

    fn init(self: *Fixture, gpa: Allocator, fault: *FaultStorage) !void {
        self.clock = .{ .now_ms = 1_000 };
        self.prng = .init(0);
        self.mem = .init(gpa, self.clock.clock(), self.prng.random());
        errdefer self.mem.deinit();
        self.raw = try self.mem.open();
        errdefer self.raw.close();
        try self.raw.writeAt(initial, 0);
        const inner = try self.mem.open();
        errdefer inner.close();
        self.file = try fault.wrap(inner);
    }

    fn deinit(self: *Fixture) void {
        self.file.close();
        self.raw.close();
        self.mem.deinit();
    }

    fn expectContent(self: *Fixture, expected: []const u8) !void {
        var buffer: [32]u8 = undefined;
        const len = try self.raw.readAt(&buffer, 0);
        try testing.expectEqualStrings(expected, buffer[0..len]);
    }

    /// Restores the starting state and runs one operation. Checks that it took effect if it
    /// succeeds, and that nothing changed if it fails.
    fn expectOp(self: *Fixture, op: FaultStorage.Op, fails: bool) !void {
        try self.raw.truncate(0);
        try self.raw.writeAt(initial, 0);
        (try self.raw.openSibling("-journal", .{ .create = true })).close();

        var buffer: [4]u8 = undefined;
        const result: Error!void = switch (op) {
            .read => if (self.file.readAt(&buffer, 2)) |len| {
                try testing.expectEqualStrings("2345", buffer[0..len]);
            } else |err| err,
            .write => self.file.writeAt("ab", 0),
            .sync => self.file.sync(.normal),
            .truncate => self.file.truncate(3),
            .delete => self.file.deleteSibling("-journal"),
        };
        if (fails) {
            try testing.expectError(error.InputOutput, result);
        } else {
            try result;
        }
        try self.expectContent(if (fails) initial else switch (op) {
            .write => "ab23456789",
            .truncate => "012",
            else => initial,
        });
        try testing.expectEqual(fails or op != .delete, try self.raw.siblingExists("-journal"));
    }
};

test "fault: each operation fails once at n" {
    for (std.enums.values(FaultStorage.Op)) |target| {
        for (1..5) |n| {
            var fault: FaultStorage = .init(testing.allocator, .{ .n = n, .options = .{ .op = target } });
            var fixture: Fixture = undefined;
            try fixture.init(testing.allocator, &fault);
            defer fixture.deinit();

            // Operations that were not chosen are not counted and do not fail.
            for (1..7) |round| {
                for (std.enums.values(FaultStorage.Op)) |op| {
                    try fixture.expectOp(op, op == target and round == n);
                }
            }
            try testing.expectEqual(6, fault.count);
            try testing.expectEqual(1, fault.injected);
        }
    }
}

test "fault: persistent failure from n on" {
    // All five kinds are counted together, and from the n-th on every operation fails.
    const ops = std.enums.values(FaultStorage.Op);
    for (1..ops.len * 2 + 1) |n| {
        var fault: FaultStorage = .init(testing.allocator, .{ .n = n, .options = .{ .mode = .persistent } });
        var fixture: Fixture = undefined;
        try fixture.init(testing.allocator, &fault);
        defer fixture.deinit();

        for (1..ops.len * 3 + 1) |i| try fixture.expectOp(ops[(i - 1) % ops.len], i >= n);
        try testing.expectEqual(ops.len * 3, fault.count);
        try testing.expectEqual(ops.len * 3 + 1 - n, fault.injected);
    }
}

test "fault: short write" {
    const cases = [_]struct { short_write: usize, bytes: []const u8, expected: []const u8 }{
        .{ .short_write = 0, .bytes = "abcd", .expected = "0123456789" },
        .{ .short_write = 1, .bytes = "abcd", .expected = "01234567a9" },
        .{ .short_write = 3, .bytes = "abcd", .expected = "01234567abc" },
        // Even if the chosen length is the requested length or more, not everything is written.
        .{ .short_write = 4, .bytes = "abcd", .expected = "01234567abc" },
        .{ .short_write = std.math.maxInt(usize), .bytes = "abcd", .expected = "01234567abc" },
        .{ .short_write = 4, .bytes = "a", .expected = "0123456789" },
        .{ .short_write = 4, .bytes = "", .expected = "0123456789" },
    };
    for (cases) |case| {
        var fault: FaultStorage = .init(testing.allocator, .{
            .n = 1,
            .options = .{ .short_write = case.short_write },
        });
        var fixture: Fixture = undefined;
        try fixture.init(testing.allocator, &fault);
        defer fixture.deinit();

        try testing.expectError(error.InputOutput, fixture.file.writeAt(case.bytes, 8));
        try fixture.expectContent(case.expected);
        // The next write is kept in full.
        try fixture.file.writeAt("wxyz", 8);
        try fixture.expectContent("01234567wxyz");
    }
}

/// Does seven counted operations, including sibling file operations and `syncDir`.
fn journaledWrite(runs: *u64, fault: *FaultStorage) !void {
    runs.* += 1;
    try testing.expectEqual(runs.*, fault.fault.n);
    var fixture: Fixture = undefined;
    try fixture.init(testing.allocator, fault);
    defer fixture.deinit();
    const file = fixture.file;

    var buffer: [4]u8 = undefined;
    _ = try file.readAt(&buffer, 0);
    {
        const journal = try file.openSibling("-journal", .{ .create = true });
        defer journal.close();
        try journal.writeAt(&buffer, 0);
        try journal.sync(.normal);
    }
    try file.syncDir();
    try file.writeAt("abcd", 0);
    try file.truncate(4);
    try file.deleteSibling("-journal");
    try fixture.expectContent("abcd");
}

test "fault: loop runs until success" {
    for (std.enums.values(FaultStorage.Mode)) |mode| {
        var runs: u64 = 0;
        const failures = try FaultStorage.runUntilSuccess(testing.allocator, .{ .mode = mode }, &runs, journaledWrite);
        try testing.expectEqual(7, failures);
        try testing.expectEqual(8, runs);
    }

    // With a filter, there are as many failures as operations of that kind. `syncDir` counts as a
    // sync.
    const expected: std.enums.EnumArray(FaultStorage.Op, u64) = .init(.{
        .read = 1,
        .write = 2,
        .sync = 2,
        .truncate = 1,
        .delete = 1,
    });
    for (std.enums.values(FaultStorage.Op)) |op| {
        var runs: u64 = 0;
        const failures = try FaultStorage.runUntilSuccess(testing.allocator, .{ .op = op }, &runs, journaledWrite);
        try testing.expectEqual(expected.get(op), failures);
    }
}

test "fault: loop reports errors it did not cause" {
    const processes = struct {
        /// A process whose check after the failure does not pass.
        fn checkFails(_: void, fault: *FaultStorage) !void {
            var fixture: Fixture = undefined;
            try fixture.init(testing.allocator, fault);
            defer fixture.deinit();
            fixture.file.sync(.normal) catch return error.Corrupt;
        }

        /// A process whose reads and writes fail although nothing was injected.
        fn failsAlone(_: void, _: *FaultStorage) !void {
            return error.InputOutput;
        }

        fn swallows(_: void, fault: *FaultStorage) !void {
            var fixture: Fixture = undefined;
            try fixture.init(testing.allocator, fault);
            defer fixture.deinit();
            fixture.file.sync(.normal) catch {};
        }
    };
    const run = FaultStorage.runUntilSuccess;
    try testing.expectError(error.Corrupt, run(testing.allocator, .{}, {}, processes.checkFails));
    try testing.expectError(error.InputOutput, run(testing.allocator, .{}, {}, processes.failsAlone));
    try testing.expectError(error.FaultSwallowed, run(testing.allocator, .{}, {}, processes.swallows));
}

test "fault: other operations pass through uncounted" {
    var fault: FaultStorage = .init(testing.allocator, .{ .n = 1, .options = .{ .mode = .persistent } });
    var fixture: Fixture = undefined;
    try fixture.init(testing.allocator, &fault);
    defer fixture.deinit();
    const file = fixture.file;

    try testing.expectEqual(Fixture.initial.len, try file.size());
    try testing.expectError(error.FileNotFound, file.openSibling("-wal", .{}));
    (try file.openSibling("-wal", .{ .create = true })).close();
    try testing.expect(try file.siblingExists("-wal"));
    try file.lock(.shared);
    try testing.expect(!try file.isReserved());
    try file.unlock(.none);
    try testing.expectEqual(1_000, file.now());

    var expected_prng: std.Random.DefaultPrng = .init(0);
    var expected: [16]u8 = undefined;
    expected_prng.random().bytes(&expected);
    var bytes: [16]u8 = undefined;
    file.randomBytes(&bytes);
    try testing.expectEqualSlices(u8, &expected, &bytes);

    try testing.expectEqual(0, fault.count);
}

fn useEveryAllocation(gpa: Allocator) !void {
    var fault: FaultStorage = .init(gpa, .{ .n = std.math.maxInt(u64) });
    var fixture: Fixture = undefined;
    try fixture.init(gpa, &fault);
    defer fixture.deinit();
    const journal = try fixture.file.openSibling("-journal", .{ .create = true });
    defer journal.close();
    try journal.writeAt("journal", 0);
}

test "fault: allocation failures are reported without leaks" {
    try testing.checkAllAllocationFailures(testing.allocator, useEveryAllocation, .{});
}
