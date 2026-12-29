//! A `Storage` on real files of the OS. Works on Linux and macOS.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const posix = std.posix;
const filesystem = @import("filesystem.zig");
const open_files = @import("open_files.zig");
const storage = @import("storage.zig");
const Storage = storage.Storage;
const Clock = storage.Clock;
const Error = Storage.Error;

/// A main file and its siblings.
///
/// Do not use this on a file that libsqlite3 has open in the same process. The OS keeps one set of
/// locks per process and file, so when azito releases a lock or closes the file, the locks of
/// libsqlite3 on it are dropped too, without libsqlite3 noticing. Another process can then write at
/// the same time as libsqlite3, and data can be lost. Reading with `Database` is enough to cause
/// this. libsqlite3 in another process is safe.
pub const OsStorage = struct {
    gpa: Allocator,
    io: Io,
    /// The directory that `path` is relative to.
    dir: Io.Dir,
    /// The path of the main file. It may be a symbolic link.
    path: []const u8,
    clock: Clock,
    random: std.Random,

    /// The OS takes offsets as signed 64-bit integers.
    const max_offset = std.math.maxInt(i64);

    /// A longer chain of symbolic links is treated as a loop.
    const max_links = 40;

    /// Give up if a sibling file is deleted more times in a row than this between trying to create
    /// it and opening it. A dangling link "already exists" but cannot be opened, so without a limit
    /// this would never end.
    const max_sibling_attempts = 100;

    const File = struct {
        owner: *const OsStorage,
        /// May be shared with other `OsStorage` handles that opened the same file.
        handle: *open_files.Handle,
        /// The path of the main file, with links resolved when it was opened. The names and the
        /// directory of the siblings are derived from it.
        main_path: [:0]const u8,
        /// The lock that this handle holds. If it is stronger than shared, this is the only holder
        /// in the row of `handle`.
        held: enum { none, shared, exclusive } = .none,

        /// The caller frees the returned path with `gpa`.
        fn siblingPath(file: *const File, suffix: []const u8) Error![:0]u8 {
            return std.mem.concatWithSentinel(file.owner.gpa, u8, &.{ file.main_path, suffix }, 0);
        }

        /// Raises the shared lock to exclusive. Write locks can be placed only through a handle
        /// opened for writing. Returns `error.AccessDenied` if the file cannot be written.
        fn strengthen(file: *const File) Error!void {
            if (file.handle.mode == .read_write) return file.handle.lockExclusive();
            const owner = file.owner;
            const writable = open_files.reuse(owner.dir.handle, file.main_path, .read_write) orelse
                owner.openHandle(file.main_path, .read_write, .existing) catch |err| return hideDirectory(err);
            // While there is a lock, releasing the handle does not close it.
            defer writable.release(false);
            // The name was given to a different file after this one was opened. The siblings no
            // longer belong to this handle either.
            if (writable.row != file.handle.row) return error.InputOutput;
            return writable.lockExclusive();
        }

        fn interface(file: *File) Storage {
            return .{ .ptr = file, .vtable = &vtable };
        }

        /// Frees only the memory. Does not release `handle`.
        fn destroy(file: *File) void {
            const gpa = file.owner.gpa;
            gpa.free(file.main_path);
            gpa.destroy(file);
        }
    };

    /// `dir` and `path` are only borrowed, so the caller keeps them valid until this is no longer
    /// used.
    pub fn init(
        gpa: Allocator,
        io: Io,
        dir: Io.Dir,
        path: []const u8,
        clock: Clock,
        random: std.Random,
    ) OsStorage {
        return .{ .gpa = gpa, .io = io, .dir = dir, .path = path, .clock = clock, .random = random };
    }

    /// Opens the main file, creating it empty if there is none. `self` must not be moved while
    /// there are open handles. Returns `error.UnsupportedFilesystem` on a filesystem whose locks
    /// cannot be relied on. That is not known until the file is open, so a newly created empty file
    /// is left behind.
    pub fn open(self: *const OsStorage) Error!Storage {
        const path = self.resolveLinks() catch |err| return self.mapError(err);
        defer self.gpa.free(path);
        return self.openFile(path, path, .read_write, .create_main);
    }

    /// Opens the main file for reading only. This also works on files without write permission. If
    /// there is no file, returns `error.FileNotFound` without creating one. Writing through the
    /// returned handle is an error. `self` must not be moved while there are open handles. Returns
    /// `error.UnsupportedFilesystem` on a filesystem whose locks cannot be relied on.
    pub fn openReadOnly(self: *const OsStorage) Error!Storage {
        const path = self.resolveLinks() catch |err| return self.mapError(err);
        defer self.gpa.free(path);
        return self.openFile(path, path, .read_only, .existing);
    }

    /// If the last name in `path` is a link, follows it to the real name, so that the sibling files
    /// are the same whichever name is opened. Links to directories along the way are not resolved,
    /// because they lead to the same directory anyway.
    fn resolveLinks(self: *const OsStorage) ![:0]u8 {
        var path = try self.gpa.dupeSentinel(u8, self.path, 0);
        errdefer self.gpa.free(path);
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        for (0..max_links) |_| {
            const len = self.dir.readLink(self.io, path, &buffer) catch |err| switch (err) {
                // Reached the real file, or the name of a file yet to be created.
                error.NotLink, error.FileNotFound => return path,
                else => return err,
            };
            const target = buffer[0..len];
            // A link target is relative to the directory that holds the link.
            const parent = if (std.fs.path.isAbsolute(target)) null else std.fs.path.dirname(path);
            const next = if (parent) |dir|
                try std.mem.concatWithSentinel(self.gpa, u8, &.{ dir, "/", target }, 0)
            else
                try self.gpa.dupeSentinel(u8, target, 0);
            self.gpa.free(path);
            path = next;
        }
        return error.SymLinkLoop;
    }

    /// What to do when the file does not exist.
    const Creation = union(enum) {
        /// Returns `error.FileNotFound` without creating the file.
        existing,
        create_main,
        /// Creates the file to match this ownership and mode, which are those of the main file.
        create_sibling: Ownership,
    };

    /// Opens `path`, which is the main file or a sibling. `main_path` is the path of the main file
    /// with links resolved.
    fn openFile(
        self: *const OsStorage,
        path: [:0]const u8,
        main_path: []const u8,
        mode: open_files.Mode,
        creation: Creation,
    ) Error!Storage {
        // Allocate before opening, so that running out of memory cannot cause a failure after the
        // file has been created.
        const file = try self.gpa.create(File);
        errdefer self.gpa.destroy(file);
        const owned_path = try self.gpa.dupeSentinel(u8, main_path, 0);
        errdefer self.gpa.free(owned_path);
        const handle = open_files.reuse(self.dir.handle, path, mode) orelse
            try self.openHandle(path, mode, creation);
        errdefer handle.release(false);
        try filesystem.check(handle.fd);
        file.* = .{ .owner = self, .handle = handle, .main_path = owned_path };
        return file.interface();
    }

    fn openHandle(self: *const OsStorage, path: [:0]const u8, mode: open_files.Mode, creation: Creation) Error!*open_files.Handle {
        const reservation: open_files.Reservation = try .init();
        const opened = switch (creation) {
            // Directories are refused by the table. If they were refused here, `std.Io` would close
            // the handle without going through the table.
            .existing => self.dir.openFile(self.io, path, .{ .mode = mode }),
            .create_main => self.dir.createFile(self.io, path, .{ .read = true, .truncate = false }),
            .create_sibling => |main| self.createSibling(path, main),
        } catch |err| {
            reservation.cancel();
            // Opening a directory for writing fails here, before the table can refuse it.
            return if (err == error.IsDir) error.IsDir else self.mapError(err);
        };
        return reservation.add(opened, mode);
    }

    /// `error.IsDir` is only for opening the main file. Anywhere else, a directory in the way is
    /// `error.InputOutput`.
    fn hideDirectory(err: Error) Error {
        return if (err == error.IsDir) error.InputOutput else err;
    }

    /// Opens a sibling file. If there is none, creates it with the owner, group, and mode of
    /// `main`. An existing file is not changed.
    fn createSibling(self: *const OsStorage, path: []const u8, main: Ownership) !Io.File {
        for (0..max_sibling_attempts) |_| {
            return self.createNewSibling(path, main) catch |err| switch (err) {
                // Opening with "create if missing" here would create a file that does not match
                // `main` if the sibling was deleted in between.
                error.PathAlreadyExists => return self.dir.openFile(self.io, path, .{ .mode = .read_write }) catch |open_err| switch (open_err) {
                    error.FileNotFound => continue,
                    else => return open_err,
                },
                else => return err,
            };
        }
        return error.PathAlreadyExists;
    }

    /// A sibling file holds content of the main file, so it is created with the owner, group, and
    /// mode of the main file. Returns `error.PathAlreadyExists` if it already exists.
    fn createNewSibling(self: *const OsStorage, path: []const u8, main: Ownership) !Io.File {
        // Until the group matches, do not expose the file to anyone who cannot read the main file.
        const narrow: Io.File.Permissions = .fromMode(limitOthers(limitGroup(main.mode)));
        const handle = try self.dir.createFile(self.io, path, .{
            .read = true,
            .exclusive = true,
            .permissions = narrow,
        });
        errdefer self.discardSibling(path);
        errdefer handle.close(self.io);
        const group_matches = try matchOwner(handle.handle, main);
        try handle.setPermissions(self.io, if (group_matches) .fromMode(main.mode) else narrow);
        return handle;
    }

    /// Leaves no file with half-set permissions behind. The caller returns the original error, so a
    /// failure to delete is not reported.
    fn discardSibling(self: *const OsStorage, path: []const u8) void {
        // If a cancellation were received here, the file would not be deleted and the request would
        // be lost as well. Block it, so that it is delivered at the caller's next wait.
        const protection = self.io.swapCancelProtection(.blocked);
        defer _ = self.io.swapCancelProtection(protection);
        self.dir.deleteFile(self.io, path) catch {};
    }

    fn mapError(self: *const OsStorage, err: anyerror) Error {
        return switch (err) {
            error.FileNotFound => error.FileNotFound,
            error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => error.AccessDenied,
            error.NoSpaceLeft, error.DiskQuota => error.NoSpaceLeft,
            error.FileTooBig => error.FileTooBig,
            error.OutOfMemory, error.SystemResources => error.OutOfMemory,
            error.Canceled => {
                // `Storage` cannot return a cancellation. Keep the request, so that it reaches the
                // caller at its next wait.
                self.io.recancel();
                return error.InputOutput;
            },
            else => error.InputOutput,
        };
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
        file.handle.release(file.held != .none);
        file.destroy();
    }

    fn readAt(ptr: *anyopaque, buffer: []u8, offset: u64) Error!usize {
        const file = fromPtr(ptr);
        // No file has content past the limit of the OS. Passing such an offset gives EINVAL, so
        // stop short of it.
        if (offset >= max_offset) return 0;
        const len: usize = @intCast(@min(buffer.len, max_offset - offset));
        return file.handle.file().readPositionalAll(file.owner.io, buffer[0..len], offset) catch |err|
            file.owner.mapError(err);
    }

    fn writeAt(ptr: *anyopaque, bytes: []const u8, offset: u64) Error!void {
        if (bytes.len == 0) return;
        const file = fromPtr(ptr);
        const end = std.math.add(u64, offset, bytes.len) catch return error.FileTooBig;
        if (end > max_offset) return error.FileTooBig;
        file.handle.file().writePositionalAll(file.owner.io, bytes, offset) catch |err|
            return file.owner.mapError(err);
    }

    fn sync(ptr: *anyopaque, kind: Storage.SyncKind) Error!void {
        const fd = fromPtr(ptr).handle.fd;
        return switch (kind) {
            .data => syncData(fd),
            .normal => syncNormal(fd),
            .full => syncFull(fd),
        };
    }

    fn truncate(ptr: *anyopaque, new_size: u64) Error!void {
        const file = fromPtr(ptr);
        if (new_size > max_offset) return error.FileTooBig;
        file.handle.file().setLength(file.owner.io, new_size) catch |err| return file.owner.mapError(err);
    }

    fn size(ptr: *anyopaque) Error!u64 {
        const file = fromPtr(ptr);
        return file.handle.file().length(file.owner.io) catch |err| file.owner.mapError(err);
    }

    fn siblingExists(ptr: *anyopaque, suffix: []const u8) Error!bool {
        const file = fromPtr(ptr);
        const owner = file.owner;
        const path = try file.siblingPath(suffix);
        defer owner.gpa.free(path);
        owner.dir.access(owner.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return owner.mapError(err),
        };
        return true;
    }

    fn openSibling(ptr: *anyopaque, suffix: []const u8, options: Storage.OpenOptions) Error!Storage {
        const file = fromPtr(ptr);
        const owner = file.owner;
        const path = try file.siblingPath(suffix);
        defer owner.gpa.free(path);
        if (!options.create) return owner.openFile(path, file.main_path, file.handle.mode, .existing) catch |err| hideDirectory(err);
        const main = try readOwnership(owner.dir.handle, file.main_path);
        return owner.openFile(path, file.main_path, .read_write, .{ .create_sibling = main }) catch |err| hideDirectory(err);
    }

    fn deleteSibling(ptr: *anyopaque, suffix: []const u8) Error!void {
        const file = fromPtr(ptr);
        const owner = file.owner;
        const path = try file.siblingPath(suffix);
        defer owner.gpa.free(path);
        owner.dir.deleteFile(owner.io, path) catch |err| return owner.mapError(err);
    }

    fn syncDir(ptr: *anyopaque) Error!void {
        const file = fromPtr(ptr);
        const owner = file.owner;
        const parent = std.fs.path.dirname(file.main_path) orelse ".";
        // Without `iterate`, Linux opens the directory with O_PATH, which cannot be synced.
        const dir = owner.dir.openDir(owner.io, parent, .{ .iterate = true }) catch |err|
            return owner.mapError(err);
        defer dir.close(owner.io);
        // The caller cannot choose the kind of sync here, so use the strongest one.
        return syncFull(dir.handle);
    }

    // Locks belong to the process, and the table in `open_files` shares them among the handles of
    // the process. If the same process opens and closes the main file without going through
    // `OsStorage`, the locks taken here are dropped too.

    /// `reserved` and `pending` exist in name only for now: they succeed after taking just the
    /// shared lock, and do not protect against writers. `exclusive` can be taken even on a handle
    /// opened for reading only. Returns `error.AccessDenied` if there is no permission to write the
    /// file. On failure, only the lock held before the call remains.
    fn lock(ptr: *anyopaque, level: Storage.LockLevel) Error!void {
        const file = fromPtr(ptr);
        if (level == .none) return;
        const before = file.held;
        if (before == .none) {
            try file.handle.lockShared();
            file.held = .shared;
        }
        if (level != .exclusive or before == .exclusive) return;
        // Even if the release fails, return the first error. A remaining lock is dropped when the
        // handle is closed.
        errdefer if (before == .none) unlock(ptr, .none) catch {};
        try file.strengthen();
        file.held = .exclusive;
    }

    fn unlock(ptr: *anyopaque, level: Storage.LockLevel) Error!void {
        const file = fromPtr(ptr);
        switch (level) {
            .none => {
                if (file.held == .none) return;
                try file.handle.unlockShared();
                file.held = .none;
            },
            .shared => {
                if (file.held != .exclusive) return;
                try file.handle.weakenToShared();
                file.held = .shared;
            },
            // A lock that exists in name only cannot be lowered to, so stay exclusive.
            .reserved, .pending, .exclusive => {},
        }
    }

    /// Looks only at the locks of other processes. No handle here takes the RESERVED lock, so our
    /// own process does not need to be checked.
    fn isReserved(ptr: *anyopaque) Error!bool {
        return fromPtr(ptr).handle.isReserved();
    }

    fn isByteLocked(ptr: *anyopaque, offset: u31) Error!bool {
        return fromPtr(ptr).handle.isByteLocked(offset);
    }

    fn now(ptr: *anyopaque) i64 {
        return fromPtr(ptr).owner.clock.now();
    }

    fn randomBytes(ptr: *anyopaque, buffer: []u8) void {
        fromPtr(ptr).owner.random.bytes(buffer);
    }
};

const Ownership = struct {
    uid: posix.uid_t,
    gid: posix.gid_t,
    /// Only the permission bits.
    mode: posix.mode_t,
};

/// The `Stat` of `std.Io` has no owner, so read it directly from the OS. It is read by name,
/// because opening and closing the main file would drop this process's locks on it.
fn readOwnership(dir: posix.fd_t, path: [:0]const u8) !Ownership {
    switch (builtin.os.tag) {
        .linux => {
            const linux = std.os.linux;
            var stat: linux.Statx = undefined;
            while (true) switch (linux.errno(linux.statx(dir, path, 0, .{ .MODE = true, .UID = true, .GID = true }, &stat))) {
                .SUCCESS => break,
                .INTR => continue,
                else => |err| return osError(err),
            };
            if (!stat.mask.MODE or !stat.mask.UID or !stat.mask.GID) return error.InputOutput;
            return .{ .uid = stat.uid, .gid = stat.gid, .mode = stat.mode & 0o777 };
        },
        .macos => {
            var stat: std.c.Stat = undefined;
            while (true) switch (posix.errno(std.c.fstatat(dir, path, &stat, 0))) {
                .SUCCESS => break,
                .INTR => continue,
                else => |err| return osError(err),
            };
            return .{ .uid = stat.uid, .gid = stat.gid, .mode = stat.mode & 0o777 };
        },
        else => @compileError("OsStorage supports only Linux and macOS"),
    }
}

/// Matches the owner and group to the main file as far as allowed. Returns whether the group
/// matches. Normally only root can change the owner; other users can change the group only to one
/// they belong to.
fn matchOwner(fd: posix.fd_t, main: Ownership) Error!bool {
    if (try changeOwner(fd, main.uid, main.gid)) return true;
    return changeOwner(fd, std.math.maxInt(posix.uid_t), main.gid);
}

/// If `uid` is the maximum value, the owner is left as it is. Returns false if the change is not
/// allowed.
fn changeOwner(fd: posix.fd_t, uid: posix.uid_t, gid: posix.gid_t) Error!bool {
    while (true) switch (posix.errno(posix.system.fchown(fd, uid, gid))) {
        .SUCCESS => return true,
        .INTR => continue,
        // INVAL means that the owner has no matching ID in this user namespace, as can happen in a container.
        .PERM, .INVAL, .OPNOTSUPP => return false,
        else => |err| return osError(err),
    };
}

/// Narrows the group permissions to what other users are allowed too.
fn limitGroup(mode: posix.mode_t) posix.mode_t {
    return mode & (0o707 | (mode & 0o007) << 3);
}

/// Narrows the permissions of other users to what the group is allowed too. When the groups differ,
/// members of the main file's group are treated as other users.
fn limitOthers(mode: posix.mode_t) posix.mode_t {
    return mode & (0o770 | (mode & 0o070) >> 3);
}

fn syncData(fd: posix.fd_t) Error!void {
    switch (builtin.os.tag) {
        .linux => while (true) switch (posix.errno(posix.system.fdatasync(fd))) {
            .SUCCESS => return,
            .INTR => continue,
            else => |err| return osError(err),
        },
        // fdatasync on macOS does not promise to flush a change of size.
        .macos => return syncNormal(fd),
        else => @compileError("OsStorage supports only Linux and macOS"),
    }
}

fn syncNormal(fd: posix.fd_t) Error!void {
    while (true) switch (posix.errno(posix.system.fsync(fd))) {
        .SUCCESS => return,
        .INTR => continue,
        else => |err| return osError(err),
    };
}

fn syncFull(fd: posix.fd_t) Error!void {
    switch (builtin.os.tag) {
        // fsync on Linux also asks the device to flush its cache.
        .linux => return syncNormal(fd),
        // fsync on macOS does not make the device flush its cache.
        .macos => while (true) switch (posix.errno(std.c.fcntl(fd, std.c.F.FULLFSYNC, @as(c_int, 0)))) {
            .SUCCESS => return,
            .INTR => continue,
            // Where F_FULLFSYNC is missing, such as for files across a network, fsync is the
            // strongest.
            .INVAL, .NOTTY, .OPNOTSUPP => return syncNormal(fd),
            else => |err| return osError(err),
        },
        else => @compileError("OsStorage supports only Linux and macOS"),
    }
}

/// Turns an OS error number into an error of `Storage`.
pub fn osError(err: posix.E) Error {
    return switch (err) {
        .NOENT, .NOTDIR => error.FileNotFound,
        .ACCES, .PERM, .ROFS => error.AccessDenied,
        .NOSPC, .DQUOT => error.NoSpaceLeft,
        .NOMEM => error.OutOfMemory,
        else => error.InputOutput,
    };
}

const testing = std.testing;
const ManualClock = @import("mem_storage.zig").ManualClock;

/// The set used in the tests, created in a new temporary directory.
const Fixture = struct {
    clock: ManualClock,
    prng: std.Random.DefaultPrng,
    tmp: testing.TmpDir,
    os: OsStorage,

    pub fn init(self: *Fixture, gpa: Allocator, seed: u64) void {
        self.clock = .{ .now_ms = 1_000 };
        self.prng = .init(seed);
        self.tmp = testing.tmpDir(.{});
        self.os = .init(gpa, testing.io, self.tmp.dir, "db", self.clock.clock(), self.prng.random());
    }

    pub fn deinit(self: *Fixture) void {
        self.tmp.cleanup();
    }

    pub fn open(self: *Fixture) Error!Storage {
        return self.os.open();
    }
};

test "storage: OsStorage passes the shared suite" {
    try @import("storage_suite.zig").run(Fixture);
}

test "storage: OsStorage opens only existing files for reading" {
    var fixture: Fixture = undefined;
    fixture.init(testing.allocator, 0);
    defer fixture.deinit();
    const dir = fixture.tmp.dir;
    try testing.expectError(error.FileNotFound, fixture.os.openReadOnly());
    try testing.expectError(error.FileNotFound, dir.access(testing.io, "db", .{}));

    try dir.writeFile(testing.io, .{ .sub_path = "db", .data = "main" });
    try dir.setFilePermissions(testing.io, "db", .fromMode(0o400), .{});
    const file = try fixture.os.openReadOnly();
    defer file.close();
    var buffer: [8]u8 = undefined;
    try testing.expectEqual(4, try file.readAt(&buffer, 0));
    try testing.expectEqualStrings("main", buffer[0..4]);
    try testing.expectError(error.InputOutput, file.writeAt("x", 0));

    try dir.createDir(testing.io, "sub", .default_dir);
    fixture.os.path = "sub";
    try testing.expectError(error.IsDir, fixture.os.openReadOnly());
}

test "storage: OsStorage opened for reading opens its neighbors for reading" {
    var fixture: Fixture = undefined;
    fixture.init(testing.allocator, 0);
    defer fixture.deinit();
    const dir = fixture.tmp.dir;
    for ([_][]const u8{ "db", "db-wal" }) |name| {
        try dir.writeFile(testing.io, .{ .sub_path = name, .data = name });
        try dir.setFilePermissions(testing.io, name, .fromMode(0o400), .{});
    }
    const file = try fixture.os.openReadOnly();
    defer file.close();
    const wal = try file.openSibling("-wal", .{});
    defer wal.close();
    var buffer: [8]u8 = undefined;
    try testing.expectEqualStrings("db-wal", buffer[0..try wal.readAt(&buffer, 0)]);
    try testing.expectError(error.InputOutput, wal.writeAt("x", 0));
}

test "storage: OsStorage syncs files and directories" {
    var fixture: Fixture = undefined;
    fixture.init(testing.allocator, 0);
    defer fixture.deinit();
    try fixture.tmp.dir.createDir(testing.io, "sub", .default_dir);

    // With the main file in the starting directory, and in a directory below it.
    for ([_][]const u8{ "db", "sub/db" }) |path| {
        fixture.os.path = path;
        const file = try fixture.open();
        defer file.close();
        const journal = try file.openSibling("-journal", .{ .create = true });
        defer journal.close();
        for (std.enums.values(Storage.SyncKind)) |kind| {
            try file.writeAt(@tagName(kind), 0);
            try file.sync(kind);
            try journal.writeAt(@tagName(kind), 0);
            try journal.sync(kind);
        }
        try file.syncDir();
        try file.deleteSibling("-journal");
        try journal.syncDir();
    }
}

test "storage: OsStorage reports sync failures" {
    var fixture: Fixture = undefined;
    fixture.init(testing.allocator, 0);
    defer fixture.deinit();
    try fixture.tmp.dir.createDir(testing.io, "sub", .default_dir);
    fixture.os.path = "sub/db";
    const file = try fixture.open();
    defer file.close();

    try fixture.tmp.dir.deleteTree(testing.io, "sub");
    try testing.expectError(error.FileNotFound, file.syncDir());

    // Something opened with O_PATH can be neither read, written, nor synced.
    if (builtin.os.tag == .linux) {
        const fd = fixture.tmp.dir.handle;
        try testing.expectError(error.InputOutput, syncData(fd));
        try testing.expectError(error.InputOutput, syncNormal(fd));
        try testing.expectError(error.InputOutput, syncFull(fd));
    }
}

test "storage: OsStorage keeps files on disk under the main name" {
    var fixture: Fixture = undefined;
    fixture.init(testing.allocator, 0);
    defer fixture.deinit();
    const file = try fixture.open();
    defer file.close();
    try file.writeAt("main", 0);
    const journal = try file.openSibling("-journal", .{ .create = true });
    defer journal.close();
    try journal.writeAt("journal", 0);

    var buffer: [16]u8 = undefined;
    const dir = fixture.tmp.dir;
    try testing.expectEqualStrings("main", try dir.readFile(testing.io, "db", &buffer));
    try testing.expectEqualStrings("journal", try dir.readFile(testing.io, "db-journal", &buffer));
}

test "storage: OsStorage creates siblings with the permissions of the main file" {
    var fixture: Fixture = undefined;
    fixture.init(testing.allocator, 0);
    defer fixture.deinit();
    const file = try fixture.open();
    defer file.close();
    const dir = fixture.tmp.dir;

    // 0o666 is cut down by common umasks.
    for ([_]posix.mode_t{ 0o600, 0o640, 0o666 }) |mode| {
        try dir.setFilePermissions(testing.io, "db", .fromMode(mode), .{});
        const journal = try file.openSibling("-journal", .{ .create = true });
        defer journal.close();
        const wal = try journal.openSibling("-wal", .{ .create = true });
        defer wal.close();
        try expectMode(dir, "db-journal", mode);
        try expectMode(dir, "db-wal", mode);
        try file.deleteSibling("-journal");
        try file.deleteSibling("-wal");
    }

    // Opening an existing file again does not change its permissions.
    (try file.openSibling("-journal", .{ .create = true })).close();
    try dir.setFilePermissions(testing.io, "db-journal", .fromMode(0o600), .{});
    (try file.openSibling("-journal", .{ .create = true })).close();
    try expectMode(dir, "db-journal", 0o600);
}

test "storage: OsStorage creates siblings with the owner and group of the main file" {
    var fixture: Fixture = undefined;
    fixture.init(testing.allocator, 0);
    defer fixture.deinit();
    const file = try fixture.open();
    defer file.close();
    const dir = fixture.tmp.dir;
    try dir.setFilePermissions(testing.io, "db", .fromMode(0o640), .{});

    // When run as root, the main file can be given to another user. Otherwise that is refused, and
    // the comparison is done with our own ownership.
    const other: Ownership = .{ .uid = 12_345, .gid = 23_456, .mode = 0o640 };
    {
        const main = try dir.openFile(testing.io, "db", .{ .mode = .read_write });
        defer main.close(testing.io);
        const changed = try changeOwner(main.handle, other.uid, other.gid);
        try testing.expectEqual(changed, std.meta.eql(other, try readOwnership(dir.handle, "db")));
    }

    const journal = try file.openSibling("-journal", .{ .create = true });
    defer journal.close();
    try testing.expectEqual(try readOwnership(dir.handle, "db"), try readOwnership(dir.handle, "db-journal"));
}

test "storage: OsStorage does not widen access when the group cannot match" {
    try testing.expectEqual(0o600, limitGroup(0o600));
    try testing.expectEqual(0o600, limitGroup(0o660));
    try testing.expectEqual(0o644, limitGroup(0o664));
    try testing.expectEqual(0o666, limitGroup(0o666));
    try testing.expectEqual(0o604, limitGroup(0o604));
}

test "storage: OsStorage resolves symbolic links to the main file" {
    var fixture: Fixture = undefined;
    fixture.init(testing.allocator, 0);
    defer fixture.deinit();
    const dir = fixture.tmp.dir;
    const io = testing.io;
    try dir.createDir(io, "data", .default_dir);
    try dir.createDir(io, "links", .default_dir);
    // Opening through a link whose target does not exist yet creates the file under the real name.
    try dir.symLink(io, "../data/real.db", "links/inner.db", .{});
    try dir.symLink(io, "links/inner.db", "link.db", .{});

    fixture.os.path = "link.db";
    const linked = try fixture.open();
    defer linked.close();
    fixture.os.path = "data/real.db";
    const real = try fixture.open();
    defer real.close();
    try linked.writeAt("main", 0);
    try testing.expectEqual(4, try real.size());

    // A sibling created from either one is visible from the other.
    const journal = try linked.openSibling("-journal", .{ .create = true });
    defer journal.close();
    try dir.access(io, "data/real.db-journal", .{});
    try testing.expectError(error.FileNotFound, dir.access(io, "link.db-journal", .{}));
    try testing.expect(try real.siblingExists("-journal"));
    (try real.openSibling("-wal", .{ .create = true })).close();
    try testing.expect(try journal.siblingExists("-wal"));
    try linked.deleteSibling("-wal");
    try testing.expect(!try real.siblingExists("-wal"));

    // Even if the link changes after opening, the siblings stay with the main file that was opened.
    try dir.deleteFile(io, "link.db");
    try dir.symLink(io, "elsewhere.db", "link.db", .{});
    try testing.expect(try linked.siblingExists("-journal"));

    // syncDir flushes the directory of the real file, not that of the link.
    try linked.syncDir();
    try dir.deleteTree(io, "data");
    try testing.expectError(error.FileNotFound, linked.syncDir());
}

test "storage: OsStorage resolves absolute links and rejects loops" {
    var fixture: Fixture = undefined;
    fixture.init(testing.allocator, 0);
    defer fixture.deinit();
    const dir = fixture.tmp.dir;
    const io = testing.io;

    (try fixture.open()).close();
    const target = try dir.realPathFileAlloc(io, "db", testing.allocator);
    defer testing.allocator.free(target);
    try dir.symLink(io, target, "link.db", .{});
    fixture.os.path = "link.db";
    const file = try fixture.open();
    defer file.close();
    (try file.openSibling("-journal", .{ .create = true })).close();
    try dir.access(io, "db-journal", .{});

    try dir.symLink(io, "b", "a", .{});
    try dir.symLink(io, "a", "b", .{});
    fixture.os.path = "a";
    try testing.expectError(error.InputOutput, fixture.open());
}

fn expectMode(dir: Io.Dir, path: []const u8, expected: posix.mode_t) !void {
    const stat = try dir.statFile(testing.io, path, .{});
    try testing.expectEqual(expected, stat.permissions.toMode() & 0o777);
}

test "storage: OsStorage reports open failures" {
    var fixture: Fixture = undefined;
    fixture.init(testing.allocator, 0);
    defer fixture.deinit();

    fixture.os.path = "missing/db";
    try testing.expectError(error.FileNotFound, fixture.open());
    try fixture.tmp.dir.createDir(testing.io, "sub", .default_dir);
    fixture.os.path = "sub";
    try testing.expectError(error.IsDir, fixture.open());
}

test "storage: OsStorage reports a directory as such only in place of the main file" {
    var fixture: Fixture = undefined;
    fixture.init(testing.allocator, 0);
    defer fixture.deinit();
    const dir = fixture.tmp.dir;
    const file = try fixture.open();
    defer file.close();
    try dir.createDir(testing.io, "db-wal", .default_dir);
    try testing.expectError(error.InputOutput, file.openSibling("-wal", .{}));
    try testing.expectError(error.InputOutput, file.openSibling("-wal", .{ .create = true }));

    const reader = try fixture.os.openReadOnly();
    defer reader.close();
    try testing.expectError(error.InputOutput, reader.openSibling("-wal", .{}));
}

test "storage: OsStorage does not report a directory when it raises a lock" {
    var fixture: Fixture = undefined;
    fixture.init(testing.allocator, 0);
    defer fixture.deinit();
    const dir = fixture.tmp.dir;
    try dir.writeFile(testing.io, .{ .sub_path = "db", .data = "main" });
    const file = try fixture.os.openReadOnly();
    defer file.close();
    try dir.deleteFile(testing.io, "db");
    try dir.createDir(testing.io, "db", .default_dir);
    try testing.expectError(error.InputOutput, file.lock(.exclusive));
}

fn useEveryAllocation(gpa: Allocator) !void {
    var fixture: Fixture = undefined;
    fixture.init(gpa, 0);
    defer fixture.deinit();
    try fixture.tmp.dir.symLink(testing.io, "real", "db", .{});
    const file = try fixture.open();
    defer file.close();
    const journal = try file.openSibling("-journal", .{ .create = true });
    defer journal.close();
    try testing.expect(try file.siblingExists("-journal"));
    try file.deleteSibling("-journal");
}

test "storage: OsStorage reports allocation failures without leaks" {
    try testing.checkAllAllocationFailures(testing.allocator, useEveryAllocation, .{});
}

test "storage: OsStorage finds the neighbors of the real file when a link is opened for reading" {
    var fixture: Fixture = undefined;
    fixture.init(testing.allocator, 0);
    defer fixture.deinit();
    const dir = fixture.tmp.dir;
    const io = testing.io;
    try dir.createDir(io, "data", .default_dir);
    try dir.writeFile(io, .{ .sub_path = "data/real.db", .data = "main" });
    try dir.writeFile(io, .{ .sub_path = "data/real.db-journal", .data = "journal" });
    try dir.symLink(io, "data/real.db", "link.db", .{});
    // Going through a link to a directory also leads to the same siblings.
    try dir.symLink(io, "data", "folder", .{});

    for ([_][]const u8{ "data/real.db", "link.db", "folder/real.db" }) |path| {
        fixture.os.path = path;
        const file = try fixture.os.openReadOnly();
        defer file.close();
        try testing.expect(try file.siblingExists("-journal"));
        const journal = try file.openSibling("-journal", .{});
        defer journal.close();
        var buffer: [8]u8 = undefined;
        try testing.expectEqualStrings("journal", buffer[0..try journal.readAt(&buffer, 0)]);
    }
}

/// An `Io` that replaces some behavior of `testing.io`, to make it look as if another process or a
/// cancellation cut in at a chosen point. The replaced functions receive the `userdata` of the
/// original `Io`, so the state is kept here.
const Interference = struct {
    var vtable: Io.VTable = undefined;
    /// How many more times to delete the file when the name to create already exists.
    var deletions: usize = 0;
    var entered: Io.Event = .unset;
    var failure: FailedPermissions = .denied;

    const FailedPermissions = enum {
        /// The permission change is refused, and a cancellation arrives before the cleanup.
        denied,
        /// The permission change itself is canceled.
        canceled,
    };

    fn deletingIo(count: usize) Io {
        deletions = count;
        vtable = testing.io.vtable.*;
        vtable.dirCreateFile = createThenDelete;
        return .{ .userdata = testing.io.userdata, .vtable = &vtable };
    }

    fn createThenDelete(
        userdata: ?*anyopaque,
        dir: Io.Dir,
        path: []const u8,
        options: Io.Dir.CreateFileOptions,
    ) Io.File.OpenError!Io.File {
        return testing.io.vtable.dirCreateFile(userdata, dir, path, options) catch |err| {
            if (err == error.PathAlreadyExists and deletions > 0) {
                deletions -= 1;
                dir.deleteFile(testing.io, path) catch return error.Unexpected;
            }
            return err;
        };
    }

    fn cancelingIo(how: FailedPermissions) Io {
        entered = .unset;
        failure = how;
        vtable = testing.io.vtable.*;
        vtable.fileSetPermissions = failPermissions;
        return .{ .userdata = testing.io.userdata, .vtable = &vtable };
    }

    fn failPermissions(_: ?*anyopaque, _: Io.File, _: Io.File.Permissions) Io.File.SetPermissionsError!void {
        const io = testing.io;
        entered.set(io);
        // Wait until the cancellation arrives. If it does not, the test fails at the expectations
        // below.
        io.sleep(.fromSeconds(60), .awake) catch |err| switch (failure) {
            .canceled => return err,
            .denied => {
                io.recancel();
                return error.AccessDenied;
            },
        };
        return error.Unexpected;
    }
};

test "storage: OsStorage matches a sibling that was deleted while it was being opened" {
    var fixture: Fixture = undefined;
    fixture.init(testing.allocator, 0);
    defer fixture.deinit();
    const dir = fixture.tmp.dir;
    fixture.os.io = Interference.deletingIo(1);
    const file = try fixture.open();
    defer file.close();
    // Different both from the permissions before the group is matched and from those cut down by
    // the umask.
    try dir.setFilePermissions(testing.io, "db", .fromMode(0o660), .{});

    try dir.writeFile(testing.io, .{ .sub_path = "db-journal", .data = "old" });
    const journal = try file.openSibling("-journal", .{ .create = true });
    defer journal.close();
    try testing.expectEqual(0, Interference.deletions);
    try testing.expectEqual(0, try journal.size());
    try testing.expectEqual(try readOwnership(dir.handle, "db"), try readOwnership(dir.handle, "db-journal"));
}

const CleanupResult = struct {
    opened: Error!void,
    canceled: bool,
};

fn openThenCheckCancel(file: Storage) CleanupResult {
    // Do not leave the waiting side stuck if this ends before it reaches the permission change.
    defer Interference.entered.set(testing.io);
    const opened: Error!void = if (file.openSibling("-journal", .{ .create = true })) |journal|
        journal.close()
    else |err|
        err;
    const canceled = if (testing.io.checkCancel()) |_| false else |_| true;
    return .{ .opened = opened, .canceled = canceled };
}

test "storage: OsStorage cleans up a failed sibling and keeps the cancel request" {
    for ([_]Interference.FailedPermissions{ .denied, .canceled }) |how| {
        var fixture: Fixture = undefined;
        fixture.init(testing.allocator, 0);
        defer fixture.deinit();
        fixture.os.io = Interference.cancelingIo(how);
        const file = try fixture.open();
        defer file.close();

        var task = try testing.io.concurrent(openThenCheckCancel, .{file});
        Interference.entered.waitUncancelable(testing.io);
        const result = task.cancel(testing.io);
        try testing.expectError(switch (how) {
            .denied => error.AccessDenied,
            .canceled => error.InputOutput,
        }, result.opened);
        try testing.expect(result.canceled);
        try testing.expect(!try file.siblingExists("-journal"));
    }
}

test "storage: OsStorage leaves no empty files when memory runs out" {
    var main_failures: usize = 0;
    var sibling_failures: usize = 0;
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = fail_index });
        var fixture: Fixture = undefined;
        fixture.init(failing.allocator(), 0);
        defer fixture.deinit();
        const dir = fixture.tmp.dir;

        const file = fixture.open() catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectError(error.FileNotFound, dir.access(testing.io, "db", .{}));
            main_failures += 1;
            continue;
        };
        defer file.close();
        const journal = file.openSibling("-journal", .{ .create = true }) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectError(error.FileNotFound, dir.access(testing.io, "db-journal", .{}));
            sibling_failures += 1;
            continue;
        };
        journal.close();
        break;
    }
    try testing.expect(main_failures > 0);
    try testing.expect(sibling_failures > 0);
}

test "storage: OsStorage does not let the main group read a sibling of another group" {
    try testing.expectEqual(0o600, limitOthers(0o604));
    try testing.expectEqual(0o640, limitOthers(0o640));
    try testing.expectEqual(0o664, limitOthers(0o664));
    try testing.expectEqual(0o644, limitOthers(0o646));
    try testing.expectEqual(0o666, limitOthers(0o666));

    var fixture: Fixture = undefined;
    fixture.init(testing.allocator, 0);
    defer fixture.deinit();
    const dir = fixture.tmp.dir;
    // A mode where only the main file's group cannot read. The group can be matched only when run
    // as root.
    const main: Ownership = .{ .uid = 12_345, .gid = 23_456, .mode = 0o604 };
    const sibling = try fixture.os.createSibling("db-journal", main);
    defer sibling.close(testing.io);
    const actual = try readOwnership(dir.handle, "db-journal");
    const expected: posix.mode_t = if (actual.gid == main.gid) main.mode else 0o600;
    try testing.expectEqual(expected, actual.mode);
}

test "storage: OsStorage gives up on a sibling that never opens" {
    var fixture: Fixture = undefined;
    fixture.init(testing.allocator, 0);
    defer fixture.deinit();
    const file = try fixture.open();
    defer file.close();
    const dir = fixture.tmp.dir;
    try dir.symLink(testing.io, "missing", "db-journal", .{});
    try testing.expectError(error.InputOutput, file.openSibling("-journal", .{ .create = true }));
    // A file that does not match the main file must not be created at the target of the link.
    try testing.expectError(error.FileNotFound, dir.access(testing.io, "missing", .{}));
}
