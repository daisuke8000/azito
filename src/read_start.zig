//! Checks, before reading starts, whether it is safe to read the main file alone. Used by
//! `Database`, `check`, and the `azito` command.
//!
//! azito neither rolls back journals nor reads the WAL. If either one still holds content that is
//! needed, the main file contains uncommitted or outdated content, so it is refused.

const std = @import("std");
const FaultStorage = @import("fault_storage.zig").FaultStorage;
const header_reader = @import("header.zig");
const mem_storage = @import("mem_storage.zig");
const Storage = @import("storage.zig").Storage;
const testing = std.testing;

/// Why reading the main file alone might give something other than the last committed content.
pub const RefusedError = error{
    /// The journal (`-journal`) of a connection that stopped in the middle of writing is still
    /// there. sqlite3 rolls it back when it first reads from the database, for example with
    /// `PRAGMA schema_version`. Only opening the database is not enough. The content of the journal
    /// is not examined, so this is also returned for garbage that sqlite3 would ignore.
    HotJournal,
    /// The database is in WAL mode, and `-wal` has content or another process has it open.
    WalMode,
};

/// Every error that can happen when starting to read.
pub const Error = header_reader.Error || RefusedError;

/// What was learned while checking. The caller passes it in, and it keeps what was learned so far
/// even when an error is returned.
pub const Report = struct {
    /// The database is in WAL mode, but the exclusive lock could not be taken for lack of write
    /// permission. The shared lock alone cannot stop WAL connections during the read.
    may_race_with_wal: bool = false,
    /// The suffix of the sibling file that could not be opened or read, when that ended the check.
    unread_sibling: ?[]const u8 = null,
};

/// A WAL connection holds a read lock on the single byte at this offset of `-shm` for as long as it
/// is open.
const shm_open_offset = 128;

/// Takes the shared lock, checks whether it is safe to read the main file alone, and returns the
/// header. In WAL mode, raises the lock to exclusive. Call `file.unlock(.none)` when done reading.
/// On failure, no lock is left. If a lock cannot be taken, returns `error.Busy` without waiting.
/// Returns null for a file of size 0. Anything already in `report` is cleared first.
pub fn begin(file: Storage, report: *Report) Error!?header_reader.Salvaged {
    report.* = .{};
    try file.lock(.shared);
    // Even if the release fails, return the first error. A remaining lock is dropped when `file` is
    // closed.
    errdefer file.unlock(.none) catch {};
    try refuseHotJournal(file, report);
    return settle(file, report);
}

/// The part of `begin` after the journal check. Call with the shared lock held. The shared lock
/// remains even on failure.
pub fn settle(file: Storage, report: *Report) Error!?header_reader.Salvaged {
    const found = try header_reader.readSalvaging(file) orelse return null;
    if (!found.header.usesWal()) return found;
    report.may_race_with_wal = !try lockWal(file, report);
    // WAL connections rewrite the main file even while there is a shared lock. The header read
    // before the check may already be outdated.
    return header_reader.readSalvaging(file);
}

/// Returns `error.HotJournal` if there is a half-written journal without an owner. Call with the
/// shared lock held. Of the content, it only looks at whether the first byte is 0. If the journal
/// was replaced by another one during the check, another connection has just started writing, so it
/// returns `error.Busy`.
pub fn refuseHotJournal(file: Storage, report: *Report) Error!void {
    var first_bytes: [journal_head_len]u8 = undefined;
    const first = try readJournalHead(file, &first_bytes, report) orelse return;
    // A connection that is still writing holds the RESERVED lock until it cleans up its journal.
    // While we hold the shared lock, it cannot rewrite the main file, so the last committed content
    // can be read from the main file.
    if (try file.isReserved()) return;
    if (try file.size() == 0) return;
    // After the first look, a connection that stopped writing may have cleaned up its journal, or
    // another may have started to write. The journal header contains a random number that changes
    // with every write. If the header is the same, this journal was there when the lock was
    // checked, and it has no owner.
    var again_bytes: [journal_head_len]u8 = undefined;
    const again = try readJournalHead(file, &again_bytes, report) orelse return;
    return if (std.mem.eql(u8, first, again)) error.HotJournal else error.Busy;
}

/// The length of the journal up to the random number that changes with every write: 8 bytes of
/// magic, 4 bytes of record count, and 4 bytes of random number.
const journal_head_len = 16;

/// Returns the header of the journal. Returns null if the journal can be ignored: it does not
/// exist, its size is 0, or its first byte is 0.
fn readJournalHead(file: Storage, buffer: *[journal_head_len]u8, report: *Report) Storage.Error!?[]const u8 {
    errdefer report.unread_sibling = "-journal";
    const journal = file.openSibling("-journal", .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => |e| return e,
    };
    defer journal.close();
    const len = try journal.readAt(buffer, 0);
    return if (len == 0 or buffer[0] == 0) null else buffer[0..len];
}

/// When the main file is in WAL mode, checks that the WAL is not in use and takes the exclusive
/// lock. If the lock cannot be taken for lack of write permission, returns false and keeps the
/// shared lock.
fn lockWal(file: Storage, report: *Report) Error!bool {
    // Checked first, to tell an open connection apart from `error.Busy`.
    if (try isWalUsed(file, report)) return error.WalMode;
    file.lock(.exclusive) catch |err| switch (err) {
        error.AccessDenied => return false,
        else => |e| return e,
    };
    // A connection may have opened the database, written to it, and died between the check and the
    // lock.
    if (try isWalUsed(file, report)) return error.WalMode;
    return true;
}

/// Whether `-wal` has content, or a connection of another process has the WAL open.
fn isWalUsed(file: Storage, report: *Report) Storage.Error!bool {
    return try hasWalContent(file, report) or try isShmLocked(file, report);
}

fn hasWalContent(file: Storage, report: *Report) Storage.Error!bool {
    errdefer report.unread_sibling = "-wal";
    const wal = file.openSibling("-wal", .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return e,
    };
    defer wal.close();
    return try wal.size() > 0;
}

fn isShmLocked(file: Storage, report: *Report) Storage.Error!bool {
    errdefer report.unread_sibling = "-shm";
    const shm = file.openSibling("-shm", .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return e,
    };
    defer shm.close();
    return shm.isByteLocked(shm_open_offset);
}

/// A main file and siblings in memory, where the answers to lock calls can be chosen. Only one can
/// be used at a time.
const Fixture = struct {
    clock: mem_storage.ManualClock,
    prng: std.Random.DefaultPrng,
    mem: mem_storage.MemStorage,
    raw: Storage,
    vtable: Storage.VTable,

    var inner: *const Storage.VTable = undefined;
    var level: Storage.LockLevel = undefined;
    var is_reserved: bool = undefined;
    /// The answer when the exclusive lock is requested.
    var exclusive_answer: Storage.Error!void = undefined;
    /// When the chosen call is made, replaces the sibling file with this content, once only. With
    /// null, deletes it.
    var swap: ?struct { at: enum { reserved, exclusive }, suffix: []const u8, bytes: ?[]const u8 } = undefined;

    fn init(self: *Fixture, version: u8) !void {
        self.clock = .{};
        self.prng = .init(0);
        self.mem = .init(testing.allocator, self.clock.clock(), self.prng.random());
        errdefer self.mem.deinit();
        self.raw = try self.mem.open();
        errdefer self.raw.close();
        var bytes: [512]u8 = @splat(0);
        bytes[0..16].* = "SQLite format 3\x00".*;
        bytes[16..24].* = .{ 2, 0, version, version, 0, 64, 32, 32 };
        try self.raw.writeAt(&bytes, 0);
        inner = self.raw.vtable;
        self.vtable = inner.*;
        self.vtable.lock = lock;
        self.vtable.unlock = unlock;
        self.vtable.isReserved = isReserved;
        level = .none;
        is_reserved = false;
        exclusive_answer = {};
        swap = null;
    }

    fn deinit(self: *Fixture) void {
        self.raw.close();
        self.mem.deinit();
    }

    fn file(self: *Fixture) Storage {
        return .{ .ptr = self.raw.ptr, .vtable = &self.vtable };
    }

    fn put(storage: Storage, suffix: []const u8, bytes: ?[]const u8) Storage.Error!void {
        const content = bytes orelse return storage.deleteSibling(suffix);
        const sibling = try storage.openSibling(suffix, .{ .create = true });
        defer sibling.close();
        try sibling.truncate(0);
        try sibling.writeAt(content, 0);
    }

    fn swapAt(ptr: *anyopaque, at: anytype) Storage.Error!void {
        const wanted = swap orelse return;
        if (wanted.at != at) return;
        swap = null;
        try put(.{ .ptr = ptr, .vtable = inner }, wanted.suffix, wanted.bytes);
    }

    fn lock(ptr: *anyopaque, wanted: Storage.LockLevel) Storage.Error!void {
        if (wanted == .exclusive) {
            try swapAt(ptr, .exclusive);
            try exclusive_answer;
        }
        level = wanted;
    }

    fn unlock(_: *anyopaque, wanted: Storage.LockLevel) Storage.Error!void {
        level = wanted;
    }

    fn isReserved(ptr: *anyopaque) Storage.Error!bool {
        try swapAt(ptr, .reserved);
        return is_reserved;
    }

    /// Checks that `begin` returns this error and leaves no lock.
    fn expectRefused(self: *Fixture, expected: anyerror) !void {
        var report: Report = .{};
        try testing.expectError(expected, begin(self.file(), &report));
        try testing.expectEqual(.none, level);
        try testing.expectEqual(null, report.unread_sibling);
    }

    /// Checks that `begin` succeeds and that the lock is raised to `expected`.
    fn expectBegun(self: *Fixture, expected: Storage.LockLevel) !struct { found: ?header_reader.Salvaged, may_race_with_wal: bool } {
        var report: Report = .{};
        const found = try begin(self.file(), &report);
        try testing.expectEqual(expected, level);
        try testing.expectEqual(null, report.unread_sibling);
        level = .none;
        return .{ .found = found, .may_race_with_wal = report.may_race_with_wal };
    }
};

const magic = "\xd9\xd5\x05\xf9\x20\xa1\x63\xd7";

test "read start: a journal is hot only when all four conditions hold" {
    var fixture: Fixture = undefined;
    try fixture.init(1);
    defer fixture.deinit();
    _ = try fixture.expectBegun(.shared);
    for ([_][]const u8{ magic ++ "\x00\x00\x00\x01rand", "g", "garbage that is not a journal" }) |bytes| {
        try Fixture.put(fixture.raw, "-journal", bytes);
        try fixture.expectRefused(error.HotJournal);
        Fixture.is_reserved = true;
        _ = try fixture.expectBegun(.shared);
        Fixture.is_reserved = false;
    }
    for ([_][]const u8{ "", "\x00", "\x00" ++ magic }) |bytes| {
        try Fixture.put(fixture.raw, "-journal", bytes);
        _ = try fixture.expectBegun(.shared);
    }
    try Fixture.put(fixture.raw, "-journal", magic);
    try fixture.raw.truncate(0);
    try testing.expectEqual(null, (try fixture.expectBegun(.shared)).found);
}

test "read start: a journal that is removed or replaced while it is looked at is not hot" {
    var fixture: Fixture = undefined;
    try fixture.init(1);
    defer fixture.deinit();
    const old = magic ++ "\x00\x00\x00\x01old!";
    for ([_]?[]const u8{ null, "" }) |bytes| {
        try Fixture.put(fixture.raw, "-journal", old);
        Fixture.swap = .{ .at = .reserved, .suffix = "-journal", .bytes = bytes };
        _ = try fixture.expectBegun(.shared);
        try testing.expectEqual(null, Fixture.swap);
    }
    try Fixture.put(fixture.raw, "-journal", old);
    Fixture.swap = .{ .at = .reserved, .suffix = "-journal", .bytes = magic ++ "\x00\x00\x00\x01new!" };
    try fixture.expectRefused(error.Busy);
}

test "read start: a WAL file is read under the exclusive lock, and only while its WAL is empty" {
    var fixture: Fixture = undefined;
    try fixture.init(2);
    defer fixture.deinit();
    try testing.expect(!(try fixture.expectBegun(.exclusive)).may_race_with_wal);
    try Fixture.put(fixture.raw, "-wal", "");
    try Fixture.put(fixture.raw, "-shm", "");
    _ = try fixture.expectBegun(.exclusive);
    // Whether the content is readable does not matter. Even a single byte is refused.
    try Fixture.put(fixture.raw, "-wal", "x");
    try fixture.expectRefused(error.WalMode);
    try Fixture.put(fixture.raw, "-wal", "");
    // Something was written between the check and the lock.
    Fixture.swap = .{ .at = .exclusive, .suffix = "-wal", .bytes = "x" };
    try fixture.expectRefused(error.WalMode);
}

test "read start: either version byte marks a WAL file, and the page count is judged after that" {
    var fixture: Fixture = undefined;
    try fixture.init(1);
    defer fixture.deinit();
    try Fixture.put(fixture.raw, "-wal", "x");
    _ = try fixture.expectBegun(.shared);
    for ([_][2]u8{ .{ 2, 1 }, .{ 1, 2 }, .{ 2, 2 } }) |versions| {
        try fixture.raw.writeAt(&versions, 18);
        try fixture.expectRefused(error.WalMode);
    }
    // When a checkpoint stops halfway, the page count in the header is larger than the size of the
    // main file.
    try fixture.raw.writeAt("\x00\x00\x00\x09", 28);
    try fixture.expectRefused(error.WalMode);
}

test "read start: without permission to write, a WAL file is read under the shared lock and marked" {
    var fixture: Fixture = undefined;
    try fixture.init(2);
    defer fixture.deinit();
    Fixture.exclusive_answer = error.AccessDenied;
    const start = try fixture.expectBegun(.shared);
    try testing.expect(start.may_race_with_wal);
    try testing.expect(start.found != null);
    for ([_]Storage.Error{ error.Busy, error.InputOutput }) |err| {
        Fixture.exclusive_answer = err;
        try fixture.expectRefused(err);
    }
}

test "read start: every failed read is reported and leaves no lock" {
    for ([_]u8{ 1, 2 }) |version| {
        var fixture: Fixture = undefined;
        try fixture.init(version);
        defer fixture.deinit();
        const failures = try FaultStorage.runUntilSuccess(testing.allocator, .{ .op = .read }, &fixture, struct {
            fn process(context: *Fixture, fault: *FaultStorage) !void {
                try Fixture.put(context.raw, "-journal", magic ++ "old!");
                Fixture.swap = .{ .at = .reserved, .suffix = "-journal", .bytes = "" };
                Fixture.level = .none;
                var opened = try context.mem.open();
                opened.vtable = &context.vtable;
                const file = try fault.wrap(opened);
                defer file.close();
                errdefer testing.expectEqual(.none, Fixture.level) catch @panic("a lock is left");
                var report: Report = .{};
                _ = try begin(file, &report);
            }
        }.process);
        // Two reads of the journal header and one of the main file header. In WAL mode, one more
        // read of the main file header after the lock is raised.
        const expected: u64 = if (version == 1) 3 else 4;
        try testing.expectEqual(expected, failures);
    }
}

test "read start: what was found out is kept when the start fails later" {
    var fixture: Fixture = undefined;
    try fixture.init(2);
    defer fixture.deinit();
    Fixture.exclusive_answer = error.AccessDenied;
    // The second read, that of the header after the lock could not be raised, fails.
    for ([_]bool{ false, true }, 1..) |expected, n| {
        var fault: FaultStorage = .init(testing.allocator, .{ .n = n, .options = .{ .op = .read } });
        var opened = try fixture.mem.open();
        opened.vtable = &fixture.vtable;
        const file = try fault.wrap(opened);
        defer file.close();
        var report: Report = .{};
        try testing.expectError(error.InputOutput, begin(file, &report));
        try testing.expectEqual(expected, report.may_race_with_wal);
        // A failure to read the main file must not be blamed on a sibling file.
        try testing.expectEqual(null, report.unread_sibling);
    }
}

/// Only the sibling file with the suffix `hidden` cannot be opened.
const Denying = struct {
    var hidden: []const u8 = undefined;

    fn openSibling(ptr: *anyopaque, suffix: []const u8, options: Storage.OpenOptions) Storage.Error!Storage {
        if (std.mem.eql(u8, suffix, hidden)) return error.AccessDenied;
        return Fixture.inner.openSibling(ptr, suffix, options);
    }
};

test "read start: a neighbor that cannot be opened is named" {
    var fixture: Fixture = undefined;
    try fixture.init(2);
    defer fixture.deinit();
    fixture.vtable.openSibling = Denying.openSibling;
    for ([_][]const u8{ "-journal", "-wal", "-shm" }) |suffix| {
        Denying.hidden = suffix;
        var report: Report = .{};
        try testing.expectError(error.AccessDenied, begin(fixture.file(), &report));
        try testing.expectEqualStrings(suffix, report.unread_sibling.?);
        try testing.expectEqual(.none, Fixture.level);
    }
}
