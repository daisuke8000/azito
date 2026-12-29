//! The table, one per process, of the files this process has open. `OsStorage` goes through it for
//! every open, lock, and close.
//!
//! POSIX locks belong to a pair of a process and a file. When a process closes any of its handles
//! on a file, all of its locks on that file are dropped. So this table keeps one row per (device,
//! inode) and shares the handles and the locks. While there is a lock, handles are not closed; they
//! are closed after every lock is gone. Code that opens and closes the same file without going
//! through this table breaks this protection.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const List = std.DoublyLinkedList;
const posix = std.posix;
const lock_offset = @import("pager.zig").lock_offset;
const osError = @import("os_storage.zig").osError;
const Error = @import("storage.zig").Storage.Error;

/// How a handle is opened.
pub const Mode = Io.Dir.OpenFileOptions.Mode;

/// One open file.
const Row = struct {
    identity: Identity,
    /// A list of `Handle`. A row whose list becomes empty is removed from the table.
    handles: List = .{},
    /// The number of `OsStorage` handles that hold the shared lock. While there is at least one,
    /// the process holds a read lock on the SHARED range.
    shared_count: usize = 0,
    /// Whether the only holder has raised its lock to exclusive. POSIX locks do not conflict
    /// between handles of the same process, so conflicts are refused here.
    is_exclusive: bool = false,
    node: List.Node = .{},

    /// On 32-bit machines, the row has a larger alignment than `node`. The cast back is safe
    /// because `node` is always inside a row.
    fn from(node: *List.Node) *Row {
        return @alignCast(@fieldParentPtr("node", node));
    }

    /// Removes one lock holder. For the last holder, releases all the OS locks first. On failure,
    /// the holder is not removed. Call with `mutex` held.
    fn dropHolder(row: *Row, fd: posix.fd_t) Error!void {
        if (row.shared_count == 1) {
            try unlockRange(fd, whole_range);
            row.is_exclusive = false;
        }
        row.shared_count -= 1;
    }

    /// If there is no lock, closes the unused handles, and removes the row if it is then empty.
    /// Call with `mutex` held.
    fn sweep(row: *Row) void {
        if (row.shared_count > 0) return;
        var next = row.handles.first;
        while (next) |node| {
            next = node.next;
            const handle: *Handle = .from(node);
            if (handle.users > 0) continue;
            row.handles.remove(node);
            closeNow(handle.fd);
            allocator.destroy(handle);
        }
        if (row.handles.first != null) return;
        rows.remove(&row.node);
        allocator.destroy(row);
    }
};

/// One OS handle, shared by everyone who opened the same file in the same mode. Every read and
/// write passes its offset, so sharing does not mix them up.
pub const Handle = struct {
    fd: posix.fd_t,
    row: *Row,
    mode: Mode,
    /// The number of users. Even at 0, the handle stays open while the row has a lock, and the next
    /// one to open the file uses it.
    users: usize = 1,
    node: List.Node = .{},

    fn from(node: *List.Node) *Handle {
        return @alignCast(@fieldParentPtr("node", node));
    }

    /// The form to pass to `std.Io`. Use `release` to close it.
    pub fn file(handle: *const Handle) Io.File {
        return .{ .handle = handle.fd, .flags = .{ .nonblocking = false } };
    }

    /// Ends one use of the handle. `holds_shared` tells whether the caller holds a shared or
    /// exclusive lock; if so, that lock is released too.
    pub fn release(handle: *Handle, holds_shared: bool) void {
        acquireMutex();
        defer mutex.unlock();
        const row = handle.row;
        if (holds_shared) row.dropHolder(handle.fd) catch {
            // Even if the release fails, the lock is dropped when the handle is closed below,
            // provided nobody else uses the file.
            row.shared_count -= 1;
            row.is_exclusive = false;
        };
        handle.users -= 1;
        row.sweep();
    }

    /// Adds one holder of the shared lock. Does not wait; returns `error.Busy` if the lock cannot
    /// be taken, which includes the case where another handle of this process holds the exclusive
    /// lock. If the process already holds the shared lock, the OS is not asked again, because that
    /// request would conflict with the PENDING lock of a connection waiting for its turn to write.
    pub fn lockShared(handle: *Handle) Error!void {
        acquireMutex();
        defer mutex.unlock();
        if (handle.row.is_exclusive) return error.Busy;
        if (handle.row.shared_count == 0) try takeShared(handle.fd);
        handle.row.shared_count += 1;
    }

    /// Raises the lock of a shared lock holder to exclusive. Call it on a writable handle. Does not
    /// wait; if the lock cannot be taken, returns `error.Busy` and goes back to holding only the
    /// shared lock. It also cannot be taken while another handle of this process holds the shared
    /// lock.
    pub fn lockExclusive(handle: *Handle) Error!void {
        std.debug.assert(handle.mode == .read_write);
        acquireMutex();
        defer mutex.unlock();
        const row = handle.row;
        std.debug.assert(row.shared_count > 0 and !row.is_exclusive);
        if (row.shared_count > 1) return error.Busy;
        try takeExclusive(handle.fd);
        row.is_exclusive = true;
    }

    /// Lowers the exclusive lock to shared. There is no moment without a lock in between.
    pub fn weakenToShared(handle: *Handle) Error!void {
        acquireMutex();
        defer mutex.unlock();
        std.debug.assert(handle.row.is_exclusive);
        try lockRange(handle.fd, .read, shared_range);
        try unlockRange(handle.fd, pending_range);
        handle.row.is_exclusive = false;
    }

    /// Removes one holder of a shared or exclusive lock. For the last holder, releases the OS lock
    /// and closes the handles that were kept waiting. On failure, the holder is not removed.
    pub fn unlockShared(handle: *Handle) Error!void {
        acquireMutex();
        defer mutex.unlock();
        const row = handle.row;
        try row.dropHolder(handle.fd);
        row.sweep();
    }

    /// Whether another process holds the RESERVED lock.
    pub fn isReserved(handle: *const Handle) Error!bool {
        return isLockedByOther(handle.fd, reserved_range);
    }

    /// Whether another process holds a lock on the single byte at `offset`.
    pub fn isByteLocked(handle: *const Handle, offset: u31) Error!bool {
        return isLockedByOther(handle.fd, .{ .start = offset, .len = 1 });
    }
};

/// The memory for putting a handle in the table. It is allocated before opening, because running
/// out of memory after opening would mean closing the handle, which drops the locks.
pub const Reservation = struct {
    row: *Row,
    handle: *Handle,

    /// Exactly one of `add` and `cancel` must be called, once.
    pub fn init() Allocator.Error!Reservation {
        const row = try allocator.create(Row);
        errdefer allocator.destroy(row);
        return .{ .row = row, .handle = try allocator.create(Handle) };
    }

    /// Gives the memory back unused.
    pub fn cancel(self: Reservation) void {
        allocator.destroy(self.handle);
        allocator.destroy(self.row);
    }

    /// Puts an open handle in the table. Takes ownership of `file` even on failure.
    pub fn add(self: Reservation, file: Io.File, mode: Mode) Error!*Handle {
        const status = statHandle(file.handle) catch |err| {
            self.cancel();
            closeUnknown(file.handle);
            return err;
        };
        if (status.is_directory) {
            // On filesystems where a directory has size 0, this keeps it from being mistaken for an
            // empty database. Directories never have our locks, so it can be closed right away.
            self.cancel();
            closeNow(file.handle);
            return error.InputOutput;
        }
        acquireMutex();
        defer mutex.unlock();
        const row = findRow(status.identity) orelse row: {
            self.row.* = .{ .identity = status.identity };
            rows.append(&self.row.node);
            break :row self.row;
        };
        if (row != self.row) allocator.destroy(self.row);
        self.handle.* = .{ .fd = file.handle, .row = row, .mode = mode };
        row.handles.append(&self.handle.node);
        return self.handle;
    }
};

/// If there is already a handle that opened the file at `path` in `mode`, adds a user and returns
/// it. This keeps the handles waiting to be closed from piling up when a file is opened and closed
/// many times while it is locked. Also returns null when the file could not be examined; the caller
/// learns the reason when it opens the file.
pub fn reuse(dir: posix.fd_t, path: [:0]const u8, mode: Mode) ?*Handle {
    acquireMutex();
    defer mutex.unlock();
    // While a row exists, its handles are open, so its inode number is not reused for another file.
    // If the number were read before taking `mutex`, the file could disappear during the wait and a
    // row for a different file with the same number could be added.
    const status = statPath(dir, path) catch return null;
    const row = findRow(status.identity) orelse return null;
    var next = row.handles.first;
    while (next) |node| : (next = node.next) {
        const handle: *Handle = .from(node);
        if (handle.mode != mode) continue;
        handle.users += 1;
        return handle;
    }
    return null;
}

/// Rows outlive the `Allocator` and `Io` of whoever created them, and another thread may remove
/// them. So neither is borrowed.
const allocator = std.heap.page_allocator;

/// Protects `rows` and everything reached from it. Closing handles and changing locks are also done
/// while holding it. Handles can use different `Io`s, which could not wake each other through an
/// `Io.Mutex`. It is held only briefly: to read an inode number, try a lock, or close a handle.
var mutex: std.atomic.Mutex = .unlocked;
/// A list of `Row`.
var rows: List = .{};

fn acquireMutex() void {
    // Even on an OS that cannot yield, spinning gets the mutex sooner or later.
    while (!mutex.tryLock()) std.Thread.yield() catch {};
}

/// Call with `mutex` held.
fn findRow(identity: Identity) ?*Row {
    var next = rows.first;
    while (next) |node| : (next = node.next) {
        const row: *Row = .from(node);
        if (std.meta.eql(row.identity, identity)) return row;
    }
    return null;
}

/// Closes a handle whose file is unknown. If any file is locked, closing might drop that lock, so
/// the handle is abandoned while still open. Losing one handle is better than losing a lock without
/// noticing.
fn closeUnknown(fd: posix.fd_t) void {
    acquireMutex();
    defer mutex.unlock();
    var next = rows.first;
    while (next) |node| : (next = node.next) {
        if (Row.from(node).shared_count > 0) return;
    }
    closeNow(fd);
}

/// A failure to close is not reported, because nothing can be done about it. An interrupted close
/// is not retried, because the handle is closed anyway.
fn closeNow(fd: posix.fd_t) void {
    _ = posix.system.close(fd);
}

/// The numbers that identify one file among the files that are open now.
const Identity = struct { device: u64, inode: u64 };

const Status = struct { identity: Identity, is_directory: bool };

fn statHandle(fd: posix.fd_t) Error!Status {
    switch (builtin.os.tag) {
        .linux => return statLinux(fd, "", std.os.linux.AT.EMPTY_PATH),
        .macos => {
            var stat: std.c.Stat = undefined;
            while (true) switch (posix.errno(std.c.fstat(fd, &stat))) {
                .SUCCESS => return fromDarwin(stat),
                .INTR => continue,
                else => |err| return osError(err),
            };
        },
        else => @compileError("OsStorage supports only Linux and macOS"),
    }
}

/// For a link, examines its target.
fn statPath(dir: posix.fd_t, path: [:0]const u8) Error!Status {
    switch (builtin.os.tag) {
        .linux => return statLinux(dir, path, 0),
        .macos => {
            var stat: std.c.Stat = undefined;
            while (true) switch (posix.errno(std.c.fstatat(dir, path, &stat, 0))) {
                .SUCCESS => return fromDarwin(stat),
                .INTR => continue,
                else => |err| return osError(err),
            };
        },
        else => @compileError("OsStorage supports only Linux and macOS"),
    }
}

fn statLinux(dir: posix.fd_t, path: [:0]const u8, flags: u32) Error!Status {
    const linux = std.os.linux;
    var stat: linux.Statx = undefined;
    while (true) switch (linux.errno(linux.statx(dir, path, flags, .{ .TYPE = true, .INO = true }, &stat))) {
        .SUCCESS => break,
        .INTR => continue,
        else => |err| return osError(err),
    };
    if (!stat.mask.TYPE or !stat.mask.INO) return error.InputOutput;
    return .{
        .identity = .{ .device = @as(u64, stat.dev_major) << 32 | stat.dev_minor, .inode = stat.ino },
        .is_directory = posix.S.ISDIR(stat.mode),
    };
}

fn fromDarwin(stat: std.c.Stat) Status {
    return .{
        // This is only compared, so the sign bit is used as it is.
        .identity = .{ .device = @as(u32, @bitCast(stat.dev)), .inode = stat.ino },
        .is_directory = posix.S.ISDIR(stat.mode),
    };
}

/// A range of bytes to lock.
const LockRange = struct { start: u31, len: u31 };

// SQLite defines these positions. They can be locked even if the file does not reach that far.
const pending_range: LockRange = .{ .start = lock_offset, .len = 1 };
const reserved_range: LockRange = .{ .start = lock_offset + 1, .len = 1 };
const shared_range: LockRange = .{ .start = lock_offset + 2, .len = 510 };
/// The three ranges above together. Releasing always covers all of them, so that a lock left by a
/// failure halfway is released too.
const whole_range: LockRange = .{ .start = lock_offset, .len = 512 };

/// Takes the shared lock. Does not wait; returns `error.Busy` if it cannot be taken. However it
/// ends, no PENDING lock is left. It goes through PENDING so that no new read starts while a
/// connection is waiting for its turn to write.
fn takeShared(fd: posix.fd_t) Error!void {
    try lockRange(fd, .read, pending_range);
    const shared = lockRange(fd, .read, shared_range);
    unlockRange(fd, pending_range) catch |err| {
        // This returns a failure, so the shared lock is not kept either. The first error is the one
        // returned, so the second is not reported.
        if (shared) |_| unlockRange(fd, shared_range) catch {} else |_| {}
        return err;
    };
    return shared;
}

/// While holding the shared lock, turns the PENDING and SHARED ranges into write locks. Does not
/// wait; if they cannot be taken, returns `error.Busy` and leaves no PENDING lock. PENDING comes
/// first to stop connections from starting new reads in the meantime.
fn takeExclusive(fd: posix.fd_t) Error!void {
    try lockRange(fd, .write, pending_range);
    // The lock on a refused range does not change, so the shared lock is still there.
    lockRange(fd, .write, shared_range) catch |err| {
        // Even if this fails, the lock goes away together with the shared lock when that is
        // released. The first error is the one returned, so the second is not reported.
        unlockRange(fd, pending_range) catch {};
        return err;
    };
}

fn lockRange(fd: posix.fd_t, kind: enum { read, write }, range: LockRange) Error!void {
    var flock = makeFlock(switch (kind) {
        .read => posix.F.RDLCK,
        .write => posix.F.WRLCK,
    }, range);
    while (true) switch (controlLock(fd, posix.F.SETLK, &flock)) {
        .SUCCESS => return,
        .INTR => continue,
        // The error number for a conflict with another process's lock depends on the OS.
        .ACCES, .AGAIN => return error.Busy,
        else => |err| return osError(err),
    };
}

fn unlockRange(fd: posix.fd_t, range: LockRange) Error!void {
    var flock = makeFlock(posix.F.UNLCK, range);
    while (true) switch (controlLock(fd, posix.F.SETLK, &flock)) {
        .SUCCESS => return,
        .INTR => continue,
        else => |err| return osError(err),
    };
}

/// Whether another process has a lock that overlaps `range`. Read locks count too.
fn isLockedByOther(fd: posix.fd_t, range: LockRange) Error!bool {
    // A write lock conflicts with both read and write locks.
    var flock = makeFlock(posix.F.WRLCK, range);
    while (true) switch (controlLock(fd, posix.F.GETLK, &flock)) {
        .SUCCESS => return flock.type != posix.F.UNLCK,
        .INTR => continue,
        else => |err| return osError(err),
    };
}

fn makeFlock(kind: i16, range: LockRange) posix.Flock {
    var flock = std.mem.zeroes(posix.Flock);
    flock.type = kind;
    flock.whence = posix.SEEK.SET;
    flock.start = range.start;
    flock.len = range.len;
    return flock;
}

fn controlLock(fd: posix.fd_t, command: i32, flock: *posix.Flock) posix.E {
    switch (builtin.os.tag) {
        .linux => {
            const linux = std.os.linux;
            return linux.errno(linux.fcntl(fd, command, @intFromPtr(flock)));
        },
        .macos => return posix.errno(std.c.fcntl(fd, command, flock)),
        else => @compileError("OsStorage supports only Linux and macOS"),
    }
}

const testing = std.testing;
const ManualClock = @import("mem_storage.zig").ManualClock;
const OsStorage = @import("os_storage.zig").OsStorage;

/// A set that opens the file `path` inside a new temporary directory.
const Fixture = struct {
    clock: ManualClock = .{},
    prng: std.Random.DefaultPrng = .init(0),
    tmp: testing.TmpDir,

    fn init() !Fixture {
        // This also checks that earlier tests left no handle open.
        try testing.expectEqual(0, rows.len());
        return .{ .tmp = testing.tmpDir(.{ .iterate = true }) };
    }

    fn deinit(self: *Fixture) void {
        self.tmp.cleanup();
    }

    fn files(self: *Fixture, path: []const u8) OsStorage {
        return .init(testing.allocator, testing.io, self.tmp.dir, path, self.clock.clock(), self.prng.random());
    }
};

fn onlyRow() !*Row {
    try testing.expectEqual(1, rows.len());
    return .from(rows.first.?);
}

fn isOpen(fd: posix.fd_t) bool {
    return posix.errno(posix.system.fcntl(fd, posix.F.GETFD, @as(usize, 0))) == .SUCCESS;
}

test "open files: a link and the real name share one row and one journal name" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const dir = fixture.tmp.dir;
    try dir.createDir(testing.io, "data", .default_dir);
    try dir.writeFile(testing.io, .{ .sub_path = "data/real.db", .data = "main" });
    try dir.symLink(testing.io, "data/real.db", "link.db", .{});
    {
        const linked_files = fixture.files("link.db");
        const linked = try linked_files.openReadOnly();
        defer linked.close();
        const real_files = fixture.files("data/real.db");
        const real = try real_files.openReadOnly();
        defer real.close();
        const row = try onlyRow();
        // The mode is the same too, so the handle is shared.
        try testing.expectEqual(1, row.handles.len());

        for ([_]@import("storage.zig").Storage{ linked, real }) |file| {
            const journal = try file.openSibling("-journal", .{ .create = true });
            defer journal.close();
            // Two rows: the main file and the journal.
            try testing.expectEqual(2, rows.len());
        }
        try testing.expect(try linked.siblingExists("-journal"));
        try testing.expect(try real.siblingExists("-journal"));
    }
    try testing.expectEqual(0, rows.len());

    var walker = try dir.walk(testing.allocator);
    defer walker.deinit();
    var journals: usize = 0;
    while (try walker.next(testing.io)) |entry| {
        if (!std.mem.endsWith(u8, entry.path, "-journal")) continue;
        try testing.expectEqualStrings("data/real.db-journal", entry.path);
        journals += 1;
    }
    try testing.expectEqual(1, journals);
}

test "open files: a handle stays open until the last lock on its file is gone" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const files = fixture.files("db");
    (try files.open()).close();

    const first = try files.openReadOnly();
    const row = try onlyRow();
    const second = try files.open();
    const writable: *Handle = .from(row.handles.last.?);
    const fd = writable.fd;
    try testing.expectEqual(.read_write, writable.mode);
    try first.lock(.shared);
    try second.lock(.shared);
    try testing.expectEqual(2, row.shared_count);

    // Closing without releasing removes only its own hold.
    second.close();
    try testing.expectEqual(1, row.shared_count);
    try testing.expect(isOpen(fd));
    // The waiting handle is reused, so there are no more of them.
    for (0..100) |_| (try files.open()).close();
    try testing.expectEqual(2, row.handles.len());
    // Handles of other files are not kept waiting.
    const other_files = fixture.files("other");
    (try other_files.open()).close();
    try testing.expectEqual(row, try onlyRow());

    try first.unlock(.none);
    try testing.expect(!isOpen(fd));
    try testing.expectEqual(1, row.handles.len());
    first.close();
    try testing.expectEqual(0, rows.len());
}

test "open files: a new file under an old name gets its own row" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const dir = fixture.tmp.dir;
    const files = fixture.files("db");
    try dir.writeFile(testing.io, .{ .sub_path = "db", .data = "old" });
    const old = try files.openReadOnly();
    defer old.close();
    try dir.writeFile(testing.io, .{ .sub_path = "new", .data = "newer" });
    try dir.rename("new", dir, "db", testing.io);
    const new = try files.openReadOnly();
    defer new.close();
    try testing.expectEqual(2, rows.len());
    try testing.expectEqual(3, try old.size());
    try testing.expectEqual(5, try new.size());
}

test "open files: failed opens leave nothing in the table" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    try fixture.tmp.dir.createDir(testing.io, "sub", .default_dir);
    const missing = fixture.files("missing");
    try testing.expectError(error.FileNotFound, missing.openReadOnly());
    const directory = fixture.files("sub");
    try testing.expectError(error.InputOutput, directory.openReadOnly());
    try testing.expectEqual(0, rows.len());
}

test "open files: a handle of an unknown file is not closed while any lock is held" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const files = fixture.files("db");
    const file = try files.open();
    defer file.close();
    const unknown = try fixture.tmp.dir.openFile(testing.io, "db", .{});
    try file.lock(.shared);
    closeUnknown(unknown.handle);
    try testing.expect(isOpen(unknown.handle));
    try file.unlock(.none);
    closeUnknown(unknown.handle);
    try testing.expect(!isOpen(unknown.handle));
}

/// Repeats open, lock, read, and close. Stops at the first failure.
fn churn(files: *const OsStorage, result: *anyerror!void) void {
    result.* = for (0..200) |i| {
        churnOnce(files, i) catch |err| break err;
    } else {};
}

fn churnOnce(files: *const OsStorage, i: usize) !void {
    const file = if (i % 3 == 0) try files.open() else try files.openReadOnly();
    defer file.close();
    try file.lock(.shared);
    var buffer: [8]u8 = undefined;
    try testing.expectEqualStrings("main", buffer[0..try file.readAt(&buffer, 0)]);
    // In the other rounds, the file is closed while still locked.
    if (i % 2 == 0) try file.unlock(.none);
}

test "open files: threads that open and close at the same time leave an empty table" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    var files: [2]OsStorage = undefined;
    for (&files, [_][]const u8{ "a", "b" }) |*item, name| {
        try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = "main" });
        item.* = fixture.files(name);
    }
    var results: [8]anyerror!void = @splat({});
    {
        var threads: [results.len]std.Thread = undefined;
        var started: usize = 0;
        defer for (threads[0..started]) |thread| thread.join();
        for (&threads, &results, 0..) |*thread, *result, i| {
            thread.* = try std.Thread.spawn(.{}, churn, .{ &files[i % files.len], result });
            started += 1;
        }
    }
    for (results) |result| try result;
    try testing.expectEqual(0, rows.len());
}

fn reuseLater(dir: posix.fd_t, started: *std.atomic.Value(bool), found: *?*Handle) void {
    started.store(true, .release);
    found.* = reuse(dir, "db", .read_only);
}

test "open files: a name that changes while another thread uses the table leads to the new file" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const dir = fixture.tmp.dir;
    try dir.writeFile(testing.io, .{ .sub_path = "db", .data = "old" });
    try dir.writeFile(testing.io, .{ .sub_path = "new", .data = "newer" });
    const old_files = fixture.files("db");
    const old = try old_files.openReadOnly();
    defer old.close();
    const new_files = fixture.files("new");
    const new = try new_files.openReadOnly();
    defer new.close();
    const new_handle: *Handle = .from(Row.from(rows.last.?).handles.first.?);

    var started: std.atomic.Value(bool) = .init(false);
    var found: ?*Handle = null;
    {
        acquireMutex();
        const thread = std.Thread.spawn(.{}, reuseLater, .{ dir.handle, &started, &found }) catch |err| {
            mutex.unlock();
            return err;
        };
        defer thread.join();
        defer mutex.unlock();
        while (!started.load(.acquire)) std.Thread.yield() catch {};
        // If `reuse` read the inode number before waiting for the table, it would read the old
        // number during this time.
        try testing.io.sleep(.fromMilliseconds(50), .awake);
        try dir.rename("new", dir, "db", testing.io);
    }
    defer if (found) |handle| handle.release(false);
    try testing.expectEqual(new_handle, found);
}

test "open files: the writable handle made for an exclusive lock closes with the lock" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const dir = fixture.tmp.dir;
    try dir.writeFile(testing.io, .{ .sub_path = "db", .data = "main" });
    const files = fixture.files("db");
    const file = try files.openReadOnly();
    defer file.close();
    const row = try onlyRow();
    try file.lock(.shared);
    for (0..3) |_| {
        try file.lock(.exclusive);
        try testing.expect(row.is_exclusive);
        // Lowering and raising the lock again does not add handles.
        try testing.expectEqual(2, row.handles.len());
        try file.unlock(.shared);
        try testing.expect(!row.is_exclusive);
    }
    try file.lock(.exclusive);
    const fd = Handle.from(row.handles.last.?).fd;
    // A handle opened for reading only cannot write, even after the exclusive lock.
    try testing.expectError(error.InputOutput, file.writeAt("x", 0));
    try file.unlock(.none);
    try testing.expect(!row.is_exclusive);
    try testing.expectEqual(1, row.handles.len());
    try testing.expect(!isOpen(fd));
}

test "open files: an exclusive lock is not put on another file that took the name" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const dir = fixture.tmp.dir;
    try dir.writeFile(testing.io, .{ .sub_path = "db", .data = "old" });
    const files = fixture.files("db");
    const file = try files.openReadOnly();
    defer file.close();
    try dir.writeFile(testing.io, .{ .sub_path = "new", .data = "new" });
    try dir.rename("new", dir, "db", testing.io);
    try testing.expectError(error.InputOutput, file.lock(.exclusive));
    try testing.expectEqual(0, (try onlyRow()).shared_count);
    try dir.deleteFile(testing.io, "db");
    try testing.expectError(error.FileNotFound, file.lock(.exclusive));
    try testing.expectEqual(0, (try onlyRow()).shared_count);
}
