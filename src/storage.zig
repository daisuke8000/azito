//! The interface that every read and write goes through. It separates files, locks, the clock, and
//! random numbers from their implementation.

const std = @import("std");

/// One open file. An implementation fills in the `VTable`.
pub const Storage = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    /// Every implementation returns only these errors.
    pub const Error = error{
        /// A read, write, sync, or lock operation failed.
        InputOutput,
        FileNotFound,
        /// The path given for the main file leads to a directory. A directory in the place of a
        /// sibling file is `InputOutput`.
        IsDir,
        AccessDenied,
        NoSpaceLeft,
        /// An offset or size is beyond what the implementation can handle.
        FileTooBig,
        /// Another connection holds the lock.
        Busy,
        /// The suffix cannot be used in the name of a sibling file.
        InvalidSuffix,
        /// The file is on a filesystem whose locks cannot be relied on.
        UnsupportedFilesystem,
        OutOfMemory,
    };

    /// What to flush, and how far. From weakest to strongest.
    pub const SyncKind = enum {
        /// Flushes the content and only the metadata needed to read it back, such as the size.
        data,
        /// Flushes the content and all of the file's metadata.
        normal,
        /// Like `normal`, and also makes the device flush its own cache.
        full,
    };

    /// From weakest to strongest.
    pub const LockLevel = enum { none, shared, reserved, pending, exclusive };

    /// How to open a sibling file.
    pub const OpenOptions = struct {
        /// Creates an empty file if there is none. When false, returns `error.FileNotFound`
        /// instead.
        create: bool = false,
    };

    /// Suffixes are checked by `Storage` before they are passed in here.
    pub const VTable = struct {
        close: *const fn (ptr: *anyopaque) void,
        readAt: *const fn (ptr: *anyopaque, buffer: []u8, offset: u64) Error!usize,
        writeAt: *const fn (ptr: *anyopaque, bytes: []const u8, offset: u64) Error!void,
        sync: *const fn (ptr: *anyopaque, kind: SyncKind) Error!void,
        truncate: *const fn (ptr: *anyopaque, new_size: u64) Error!void,
        size: *const fn (ptr: *anyopaque) Error!u64,
        siblingExists: *const fn (ptr: *anyopaque, suffix: []const u8) Error!bool,
        openSibling: *const fn (ptr: *anyopaque, suffix: []const u8, options: OpenOptions) Error!Storage,
        deleteSibling: *const fn (ptr: *anyopaque, suffix: []const u8) Error!void,
        syncDir: *const fn (ptr: *anyopaque) Error!void,
        lock: *const fn (ptr: *anyopaque, level: LockLevel) Error!void,
        unlock: *const fn (ptr: *anyopaque, level: LockLevel) Error!void,
        isReserved: *const fn (ptr: *anyopaque) Error!bool,
        isByteLocked: *const fn (ptr: *anyopaque, offset: u31) Error!bool,
        now: *const fn (ptr: *anyopaque) i64,
        randomBytes: *const fn (ptr: *anyopaque, buffer: []u8) void,
    };

    /// The handle cannot be used after it is closed.
    pub fn close(self: Storage) void {
        self.vtable.close(self.ptr);
    }

    /// Returns the length read. It is shorter than `buffer` only when the end of the file was
    /// reached. The content of the rest of `buffer` is undefined.
    pub fn readAt(self: Storage, buffer: []u8, offset: u64) Error!usize {
        return self.vtable.readAt(self.ptr, buffer, offset);
    }

    /// Writes all of the bytes. After a write past the end, the hole in between reads as 0.
    pub fn writeAt(self: Storage, bytes: []const u8, offset: u64) Error!void {
        return self.vtable.writeAt(self.ptr, bytes, offset);
    }

    /// Flushes written data to the device and waits until that is done.
    pub fn sync(self: Storage, kind: SyncKind) Error!void {
        return self.vtable.sync(self.ptr, kind);
    }

    /// Sets the size to `new_size`. If that is larger than the current size, the added part reads
    /// as 0.
    pub fn truncate(self: Storage, new_size: u64) Error!void {
        return self.vtable.truncate(self.ptr, new_size);
    }

    /// The current size in bytes.
    pub fn size(self: Storage) Error!u64 {
        return self.vtable.size(self.ptr);
    }

    /// A sibling file is named after the main file plus a suffix, such as `-journal`. The suffix is
    /// added to the name of the main file even when this is called on the handle of a sibling.
    pub fn siblingExists(self: Storage, suffix: []const u8) Error!bool {
        try checkSuffix(suffix);
        return self.vtable.siblingExists(self.ptr, suffix);
    }

    /// The caller closes the returned handle.
    pub fn openSibling(self: Storage, suffix: []const u8, options: OpenOptions) Error!Storage {
        try checkSuffix(suffix);
        return self.vtable.openSibling(self.ptr, suffix, options);
    }

    /// Returns `error.FileNotFound` if there is no such file.
    pub fn deleteSibling(self: Storage, suffix: []const u8) Error!void {
        try checkSuffix(suffix);
        return self.vtable.deleteSibling(self.ptr, suffix);
    }

    /// Flushes the creation and deletion of sibling files to the directory.
    pub fn syncDir(self: Storage) Error!void {
        return self.vtable.syncDir(self.ptr);
    }

    /// Raises the lock to `level`. Returns `error.Busy` if the lock cannot be taken. Returns
    /// `error.AccessDenied` if `level` needs a write lock and there is no permission to write the
    /// file.
    ///
    /// What a level protects against depends on the implementation. `OsStorage` treats `reserved`
    /// and `pending` as a shared lock: they succeed, but do not stop other writers from taking the
    /// same level. `MemStorage` takes no lock at all, and always succeeds.
    pub fn lock(self: Storage, level: LockLevel) Error!void {
        return self.vtable.lock(self.ptr, level);
    }

    /// Lowers the lock to `level`. `.none` releases everything. `OsStorage` has no lock of its own
    /// for `reserved` and `pending`, so lowering to one of them changes nothing. `MemStorage` holds
    /// no lock, so this does nothing there.
    pub fn unlock(self: Storage, level: LockLevel) Error!void {
        return self.vtable.unlock(self.ptr, level);
    }

    /// Whether a connection in another process holds the `reserved` lock.
    pub fn isReserved(self: Storage) Error!bool {
        return self.vtable.isReserved(self.ptr);
    }

    /// Whether a connection in another process holds a read or write lock on the single byte at
    /// `offset`. The offsets that SQLite uses for locks fit in 31 bits for every file.
    pub fn isByteLocked(self: Storage, offset: u31) Error!bool {
        return self.vtable.isByteLocked(self.ptr, offset);
    }

    /// The current time, in milliseconds since 1970-01-01 00:00 UTC.
    pub fn now(self: Storage) i64 {
        return self.vtable.now(self.ptr);
    }

    /// Fills all of `buffer` with random bytes.
    pub fn randomBytes(self: Storage, buffer: []u8) void {
        self.vtable.randomBytes(self.ptr, buffer);
    }

    /// Refused because an empty suffix names the main file, and a separator could name another
    /// directory.
    fn checkSuffix(suffix: []const u8) Error!void {
        if (suffix.len == 0) return error.InvalidSuffix;
        if (std.mem.findAny(u8, suffix, "/\\\x00") != null) return error.InvalidSuffix;
    }
};

/// A clock passed in from outside. For random numbers, `std.Random` is used as it is.
pub const Clock = struct {
    ptr: *anyopaque,
    nowFn: *const fn (ptr: *anyopaque) i64,

    /// Milliseconds since 1970-01-01 00:00 UTC.
    pub fn now(self: Clock) i64 {
        return self.nowFn(self.ptr);
    }
};
