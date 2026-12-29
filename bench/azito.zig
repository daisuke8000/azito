//! Reads with azito. It has the same interface as `Reader` in `sqlite.zig`.

const std = @import("std");
const azito = @import("azito");
const measurement = @import("measurement.zig");
const conditions = measurement.conditions;
const Digest = measurement.Digest;

/// The same allocator as the `azito` command. The benchmark links libc, so the default choice would become the `malloc` of C.
const gpa = std.heap.smp_allocator;

/// An open file and its table `t`. It must not move after `open`.
pub const Reader = struct {
    clock: azito.ManualClock,
    prng: std.Random.DefaultPrng,
    files: azito.OsStorage,
    file: azito.Storage,
    db: *azito.Database,
    table: azito.database.Table,
    /// Set only from `beginLookups` to `endLookups`, and from `readFirst` to `close`.
    cursor: ?azito.database.Cursor,

    pub fn open(self: *Reader, io: std.Io, path: [:0]const u8) !void {
        // Reading does not use the clock or the random numbers.
        self.clock = .{};
        self.prng = .init(0);
        self.files = .init(gpa, io, .cwd(), path, self.clock.clock(), self.prng.random());
        self.cursor = null;
        self.file = try self.files.openReadOnly();
        errdefer self.file.close();
        self.db = try .open(gpa, self.file, .{ .cache_pages = conditions.cache_pages });
        errdefer self.db.close();
        self.table = try self.db.table("t");
    }

    pub fn close(self: *Reader) !void {
        if (self.cursor) |*cursor| cursor.deinit();
        self.db.close();
        self.file.close();
    }

    /// azito has no settings to check. The cache size given when opening is used as it is.
    pub fn checkSettings(_: *Reader) !void {}

    /// Reads the first row. Holds the lock until `close`.
    pub fn readFirst(self: *Reader, digest: *Digest) !void {
        self.cursor = try self.table.cursor();
        if (!try self.cursor.?.first()) return error.MissingRow;
        try addRow(&self.cursor.?, digest);
    }

    /// Reads all rows in rowid order and returns how many there are. Holds the lock only during the call.
    pub fn scan(self: *Reader, digest: *Digest) !u64 {
        var cursor = try self.table.cursor();
        defer cursor.deinit();
        var count: u64 = 0;
        var found = try cursor.first();
        while (found) : (found = try cursor.next()) {
            try addRow(&cursor, digest);
            count += 1;
        }
        return count;
    }

    /// Takes the lock, and holds it until `endLookups`.
    pub fn beginLookups(self: *Reader) !void {
        self.cursor = try self.table.cursor();
    }

    pub fn lookup(self: *Reader, rowid: i64, digest: *Digest) !void {
        const cursor = &self.cursor.?;
        if (try cursor.seek(rowid) != .exact) return error.MissingRow;
        try addRow(cursor, digest);
    }

    pub fn endLookups(self: *Reader) !void {
        self.cursor.?.deinit();
        self.cursor = null;
    }

    fn addRow(cursor: *azito.database.Cursor, digest: *Digest) !void {
        for (try cursor.readRow()) |value| switch (value) {
            .null => digest.addNull(),
            .integer => |integer| digest.addInteger(integer),
            .real => |real| digest.addReal(real),
            .text => |text| digest.addText(text.bytes),
            .blob => |bytes| digest.addBlob(bytes),
        };
    }
};
