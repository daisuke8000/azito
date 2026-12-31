//! Tests of locks. A separate process, `lockprobe`, looks at the locks that the real sqlite3 and azito hold.
//!
//! Locks belong to a process, so the process of these tests is the one that holds the locks of azito. If it opens and closes the same file
//! without azito while it holds them, the locks are dropped. So leave all other reading and writing to child processes.

const std = @import("std");
const testing = std.testing;
const options = @import("options");
const child = @import("oracle/child.zig");
const oracle = @import("oracle/sqlite3.zig");
const azito = @import("azito");
const workspace = @import("oracle/workspace.zig");
const Workspace = workspace.Workspace;

/// Where the locks of SQLite are: PENDING, RESERVED and SHARED.
const ranges = [_][]const u8{ "0x40000000:1", "0x40000001:1", "0x40000002:510" };

const no_locks =
    \\0x40000000:1 none
    \\0x40000001:1 none
    \\0x40000002:510 none
    \\
;

/// Makes the tool callable from the temporary folder, by a name without spaces or symbols.
fn linkProbe(space: Workspace) !void {
    const path = try std.Io.Dir.cwd().realPathFileAlloc(space.io, options.lockprobe, space.gpa);
    defer space.gpa.free(path);
    try space.dir.symLink(space.io, path, "lockprobe", .{});
}

/// Checks the locks that are visible while a sqlite3 that ran `sql` waits with its connection open.
/// `PID` in `expected` stands for the process ID of that sqlite3.
fn expectLocks(space: Workspace, sqlite3: oracle.Sqlite3, sql: []const u8, expected: []const u8) !void {
    try linkProbe(space);
    // .shell makes sqlite3 wait until the command ends. sqlite3 is the parent of the sh, which also gives us its process ID.
    const probe = comptime ".shell ./lockprobe db " ++ ranges[0] ++ " " ++ ranges[1] ++ " " ++ ranges[2];
    const result = try sqlite3.run(space, "db", &.{ "CREATE TABLE t(x);", sql, ".shell echo $PPID", probe }, .{});
    defer result.deinit(space.gpa);
    try testing.expectEqualStrings("", result.stderr);
    try testing.expect(result.term.success());

    const pid, const locks = std.mem.cutScalar(u8, result.stdout, '\n') orelse return error.UnexpectedOutput;
    const with_pid = try std.mem.replaceOwned(u8, space.gpa, expected, "PID", pid);
    defer space.gpa.free(with_pid);
    try testing.expectEqualStrings(with_pid, locks);
}

test "lock: BEGIN IMMEDIATE holds a read lock on SHARED and a write lock on RESERVED" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            try expectLocks(space, sqlite3, "BEGIN IMMEDIATE;",
                \\0x40000000:1 none
                \\0x40000001:1 write 0x40000001:1 pid PID
                \\0x40000002:510 read 0x40000002:510 pid PID
                \\
            );
        }
    }.run);
}

test "lock: BEGIN EXCLUSIVE holds a write lock on 512 bytes" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            try expectLocks(space, sqlite3, "BEGIN EXCLUSIVE;",
                \\0x40000000:1 write 0x40000000:512 pid PID
                \\0x40000001:1 write 0x40000000:512 pid PID
                \\0x40000002:510 write 0x40000000:512 pid PID
                \\
            );
        }
    }.run);
}

test "lock: a connection that ended its transaction holds no locks" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            try expectLocks(space, sqlite3, "BEGIN EXCLUSIVE; COMMIT;", no_locks);
        }
    }.run);
}

test "lock: a file that nobody has open has no locks" {
    try workspace.run(testing.allocator, testing.io, struct {
        fn run(space: Workspace) !void {
            try space.dir.writeFile(space.io, .{ .sub_path = "db", .data = "" });
            const result = try runProbe(space, &ranges);
            defer result.deinit(space.gpa);
            try testing.expectEqualStrings("", result.stderr);
            try testing.expectEqualStrings(no_locks, result.stdout);
            try testing.expect(result.term.success());
        }
    }.run, .{});
}

// Not being able to look must not be mistaken for there being no locks.
test "lock: a probe that cannot look fails instead of reporting no locks" {
    try workspace.run(testing.allocator, testing.io, struct {
        fn run(space: Workspace) !void {
            try expectProbeFails(space, &ranges); // There is no file.
            try space.dir.writeFile(space.io, .{ .sub_path = "db", .data = "" });
            try expectProbeFails(space, &.{});
            for ([_][]const u8{ "1", "x:1", "-1:1", "1:-1", "0x7fffffffffffffff:2" }) |range| {
                try expectProbeFails(space, &.{range});
            }
        }
    }.run, .{});
}

fn expectProbeFails(space: Workspace, probe_ranges: []const []const u8) !void {
    const result = try runProbe(space, probe_ranges);
    defer result.deinit(space.gpa);
    try testing.expectEqual(std.process.Child.Term{ .exited = 1 }, result.term);
    try testing.expectEqualStrings("", result.stdout);
    try testing.expect(result.stderr.len > 0);
}

fn runProbe(space: Workspace, probe_ranges: []const []const u8) !child.Result {
    const path = try std.Io.Dir.cwd().realPathFileAlloc(space.io, options.lockprobe, space.gpa);
    defer space.gpa.free(path);
    const argv = try std.mem.concat(space.gpa, []const u8, &.{ &.{ path, "db" }, probe_ranges });
    defer space.gpa.free(argv);
    return child.run(space.gpa, space.io, .{ .argv = argv, .cwd = space.dir });
}

const shared_lock =
    \\0x40000000:1 none
    \\0x40000001:1 none
    \\0x40000002:510 read 0x40000002:510 pid PID
    \\
;

/// Checks the locks that are visible on `db` now. `PID` in `expected` stands for the process ID of this test.
fn expectOwnLocks(space: Workspace, expected: []const u8) !void {
    const result = try runProbe(space, &ranges);
    defer result.deinit(space.gpa);
    try testing.expectEqualStrings("", result.stderr);
    try testing.expect(result.term.success());
    var buffer: [20]u8 = undefined;
    const pid = try std.fmt.bufPrint(&buffer, "{d}", .{std.posix.system.getpid()});
    const with_pid = try std.mem.replaceOwned(u8, space.gpa, expected, "PID", pid);
    defer space.gpa.free(with_pid);
    try testing.expectEqualStrings(with_pid, result.stdout);
}

/// `db` opened by azito for reading only.
const Opened = struct {
    clock: azito.ManualClock,
    prng: std.Random.DefaultPrng,
    /// The open file points to this, so keep it until the file is closed.
    files: azito.OsStorage,
    file: azito.Storage,

    fn init(self: *Opened, space: Workspace) !void {
        self.clock = .{};
        self.prng = .init(0);
        self.files = .init(space.gpa, space.io, space.dir, "db", self.clock.clock(), self.prng.random());
        self.file = try self.files.openReadOnly();
    }

    fn deinit(self: *Opened) void {
        self.file.close();
    }
};

/// Makes `db` with a table `t` of two rows.
fn createTable(space: Workspace, sqlite3: oracle.Sqlite3) !void {
    try expectAnswer(space, sqlite3, &.{"CREATE TABLE t(x); INSERT INTO t VALUES (1), (2);"}, "");
}

/// Checks that sqlite3 runs all of `commands` on `db` and answers `expected`.
fn expectAnswer(space: Workspace, sqlite3: oracle.Sqlite3, commands: []const []const u8, expected: []const u8) !void {
    const result = try sqlite3.run(space, "db", commands, .{});
    defer result.deinit(space.gpa);
    try testing.expectEqualStrings("", result.stderr);
    try testing.expectEqualStrings(expected, result.stdout);
    try testing.expect(result.term.success());
}

/// How another process holds a lock.
const Holder = union(enum) {
    /// The real sqlite3 runs the statements and waits with the connection open.
    sqlite3: struct { oracle.Sqlite3, []const u8 },
    /// `lockhold` puts a write lock on this range and waits.
    range: []const u8,

    /// Tells that the lock is held, and waits to be told that it can be released.
    const wait = "touch ready; while [ ! -e done ]; do sleep 0.01; done";

    fn run(self: Holder, space: Workspace) !void {
        const result = switch (self) {
            .sqlite3 => |held| try held[0].run(space, "db", &.{ held[1], ".shell " ++ wait }, .{}),
            .range => |range| result: {
                const path = try std.Io.Dir.cwd().realPathFileAlloc(space.io, options.lockhold, space.gpa);
                defer space.gpa.free(path);
                const argv = [_][]const u8{ path, "db", range, "/bin/sh", "-c", wait };
                break :result try child.run(space.gpa, space.io, .{ .argv = &argv, .cwd = space.dir });
            },
        };
        defer result.deinit(space.gpa);
        try testing.expectEqualStrings("", result.stderr);
        try testing.expect(result.term.success());
    }

    const Outcome = struct {
        result: anyerror!void = {},
        finished: std.atomic.Value(bool) = .init(false),

        fn set(self: *Outcome, holder: Holder, space: Workspace) void {
            self.result = holder.run(space);
            self.finished.store(true, .release);
        }
    };

    /// Calls `function(space, args...)` while another process holds the lock. The lock is released by the time this returns.
    fn during(self: Holder, space: Workspace, comptime function: anytype, args: anytype) !void {
        var outcome: Outcome = .{};
        const thread = try std.Thread.spawn(.{}, Outcome.set, .{ &outcome, self, space });
        const called: anyerror!void = called: {
            // Even if it cannot be told, the time limit stops the child.
            defer {
                space.dir.writeFile(space.io, .{ .sub_path = "done", .data = "" }) catch {};
                thread.join();
            }
            // The child has a time limit, so this wait always ends.
            while (!try exists(space, "ready")) {
                if (outcome.finished.load(.acquire)) break :called error.HolderStopped;
                try space.io.sleep(.fromMilliseconds(1), .awake);
            }
            break :called @call(.auto, function, .{space} ++ args);
        };
        // If the lock could not be taken, return the reason for that first.
        try outcome.result;
        try called;
        for ([_][]const u8{ "ready", "done" }) |name| try space.dir.deleteFile(space.io, name);
    }

    fn exists(space: Workspace, name: []const u8) !bool {
        space.dir.access(space.io, name, .{}) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => |e| return e,
        };
        return true;
    }
};

test "lock: azito holds only a read lock on SHARED from the first cursor to the last" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            try createTable(space, sqlite3);
            var opened: Opened = undefined;
            try opened.init(space);
            defer opened.deinit();
            try expectOwnLocks(space, no_locks);
            const db: *azito.Database = try .open(space.gpa, opened.file, .{});
            defer db.close();
            try expectOwnLocks(space, no_locks);

            const table = try db.table("t");
            // The second round shows that the lock can be taken again after it was released.
            for (0..2) |_| {
                {
                    var last = try table.cursor();
                    defer last.deinit();
                    try expectOwnLocks(space, shared_lock);
                    {
                        var other = try table.cursor();
                        defer other.deinit();
                        try testing.expect(try other.first());
                        try expectOwnLocks(space, shared_lock);
                    }
                    try expectOwnLocks(space, shared_lock);
                    try testing.expect(try last.first());
                    try testing.expect(try last.next());
                    try testing.expect(!try last.next());
                    // Reading to the end does not release the lock. Closing does.
                    try expectOwnLocks(space, shared_lock);
                }
                try expectOwnLocks(space, no_locks);
            }
        }
    }.run);
}

test "lock: a statement holds only a read lock on SHARED until it is closed, whether it ends or fails" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            try createTable(space, sqlite3);
            var opened: Opened = undefined;
            try opened.init(space);
            defer opened.deinit();
            const db: *azito.Database = try .open(space.gpa, opened.file, .{});
            defer db.close();
            for ([_]struct { []const u8, ?usize }{
                .{ "SELECT * FROM t", 2 },
                .{ "SELECT abs(-9223372036854775808) FROM t", null },
            }) |case| {
                {
                    var rows = try db.query(case[0]);
                    defer rows.deinit();
                    try expectOwnLocks(space, shared_lock);
                    if (case[1]) |count| {
                        for (0..count) |_| try testing.expect(try rows.next() != null);
                        try testing.expectEqual(null, try rows.next());
                    } else {
                        try testing.expectError(error.IntegerOverflow, rows.next());
                    }
                    try expectOwnLocks(space, shared_lock);
                }
                try expectOwnLocks(space, no_locks);
            }
            // Without a table, nothing is left to read. A statement that is refused does not start.
            var rows = try db.query("SELECT 1");
            defer rows.deinit();
            try expectOwnLocks(space, no_locks);
            try testing.expectError(error.UnknownColumn, db.query("SELECT nope FROM t"));
            try expectOwnLocks(space, no_locks);
        }
    }.run);
}

/// A `Storage` that checks the locks at every read of the main file. Only one can be used at a time.
const WatchedReads = struct {
    var space: Workspace = undefined;
    var inner: *const azito.Storage.VTable = undefined;
    var vtable: azito.Storage.VTable = undefined;
    var count: usize = 0;

    /// Returns a handle to the same thing as `file`. Only `file` needs to be closed.
    fn wrap(workspace_: Workspace, file: azito.Storage) azito.Storage {
        space = workspace_;
        inner = file.vtable;
        vtable = file.vtable.*;
        vtable.readAt = readAt;
        count = 0;
        return .{ .ptr = file.ptr, .vtable = &vtable };
    }

    fn readAt(ptr: *anyopaque, buffer: []u8, offset: u64) azito.Storage.Error!usize {
        count += 1;
        expectOwnLocks(space, shared_lock) catch |err| {
            std.debug.print("read at {d}: {t}\n", .{ offset, err });
            return error.InputOutput;
        };
        return inner.readAt(ptr, buffer, offset);
    }
};

test "lock: azito reads the table list, the rows and the pages to check only under the shared lock" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            try createTable(space, sqlite3);
            var opened: Opened = undefined;
            try opened.init(space);
            defer opened.deinit();
            const file = WatchedReads.wrap(space, opened.file);

            const db: *azito.Database = try .open(space.gpa, file, .{});
            defer db.close();
            const open_count = WatchedReads.count;
            try testing.expect(open_count > 0);
            {
                var cursor = try (try db.table("t")).cursor();
                defer cursor.deinit();
                try testing.expect(try cursor.first());
            }
            const row_count = WatchedReads.count;
            try testing.expect(row_count > open_count);
            try expectOwnLocks(space, no_locks);

            var report: azito.read_start.Report = .{};
            const problems = try azito.check.check(space.gpa, file, &report);
            defer space.gpa.free(problems);
            try testing.expectEqual(0, problems.len);
            try testing.expect(WatchedReads.count > row_count);
            try expectOwnLocks(space, no_locks);
        }
    }.run);
}

test "lock: azito releases the shared lock when the table list cannot be read" {
    try workspace.run(testing.allocator, testing.io, struct {
        fn run(space: Workspace) !void {
            try space.dir.writeFile(space.io, .{ .sub_path = "db", .data = "not a database" });
            var opened: Opened = undefined;
            try opened.init(space);
            defer opened.deinit();
            try testing.expectError(error.NotADatabase, azito.Database.open(space.gpa, opened.file, .{}));
            try expectOwnLocks(space, no_locks);
        }
    }.run, .{});
}

test "lock: while azito reads, sqlite3 can read and BEGIN IMMEDIATE but not COMMIT" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            try createTable(space, sqlite3);
            var opened: Opened = undefined;
            try opened.init(space);
            defer opened.deinit();
            const db: *azito.Database = try .open(space.gpa, opened.file, .{});
            defer db.close();
            const write = [_][]const u8{ "BEGIN IMMEDIATE;", "INSERT INTO t VALUES (3);", "SELECT 'inserted';", "COMMIT;", "SELECT 'committed';" };
            {
                var cursor = try (try db.table("t")).cursor();
                defer cursor.deinit();
                try testing.expect(try cursor.first());

                try expectAnswer(space, sqlite3, &.{"SELECT count(*) FROM t;"}, "2\n");
                const result = try sqlite3.run(space, "db", &write, .{});
                defer result.deinit(space.gpa);
                try testing.expectEqualStrings("inserted\n", result.stdout);
                try testing.expect(std.mem.find(u8, result.stderr, "database is locked") != null);
                try testing.expect(!result.term.success());

                try testing.expect(try cursor.next());
                try testing.expect(!try cursor.next());
            }
            // After the cursor is closed, others can write even while the `Database` stays open.
            try expectAnswer(space, sqlite3, &write, "inserted\ncommitted\n");
            try expectAnswer(space, sqlite3, &.{"SELECT count(*) FROM t;"}, "3\n");
        }
    }.run);
}

/// Checks that opening, making a cursor and checking all give `error.Busy` and leave no lock behind.
fn expectBusy(space: Workspace, file: azito.Storage, table: azito.database.Table, held: []const u8) !void {
    for (0..2) |_| {
        try testing.expectError(error.Busy, table.cursor());
        try testing.expectError(error.Busy, azito.Database.open(space.gpa, file, .{}));
        var report: azito.read_start.Report = .{};
        try testing.expectError(error.Busy, azito.check.check(space.gpa, file, &report));
    }
    const result = try runProbe(space, &ranges);
    defer result.deinit(space.gpa);
    var buffer: [20]u8 = undefined;
    const own = try std.fmt.bufPrint(&buffer, "pid {d}\n", .{std.posix.system.getpid()});
    try testing.expect(std.mem.find(u8, result.stdout, own) == null);
    // Only the lock of the other process is visible.
    try testing.expectEqualStrings("", result.stderr);
    var lines = std.mem.tokenizeScalar(u8, result.stdout, '\n');
    for (ranges) |range| {
        const line = lines.next() orelse return error.UnexpectedOutput;
        const is_held = std.mem.eql(u8, held, "all") or std.mem.eql(u8, held, range);
        try testing.expectEqual(is_held, std.mem.find(u8, line, " write ") != null);
        try testing.expectEqual(!is_held, std.mem.endsWith(u8, line, " none"));
    }
}

test "lock: azito is busy without waiting while another process writes, and leaves no lock behind" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            try createTable(space, sqlite3);
            var opened: Opened = undefined;
            try opened.init(space);
            defer opened.deinit();
            const db: *azito.Database = try .open(space.gpa, opened.file, .{});
            defer db.close();
            const table = try db.table("t");
            for ([_]struct { Holder, []const u8 }{
                .{ .{ .sqlite3 = .{ sqlite3, "BEGIN EXCLUSIVE;" } }, "all" },
                .{ .{ .range = ranges[0] }, ranges[0] },
                // PENDING can be taken, and then SHARED is refused.
                .{ .{ .range = ranges[2] }, ranges[2] },
            }) |case| {
                try case[0].during(space, expectBusy, .{ opened.file, table, case[1] });
                // Once the other process lets go, the same handle can read.
                var cursor = try table.cursor();
                defer cursor.deinit();
                try testing.expect(try cursor.first());
            }
            try expectOwnLocks(space, no_locks);
        }
    }.run);
}

test "lock: a storage that already holds the shared lock keeps it while a writer waits" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            try createTable(space, sqlite3);
            var opened: Opened = undefined;
            try opened.init(space);
            defer opened.deinit();
            try opened.file.lock(.shared);
            try (Holder{ .range = ranges[0] }).during(space, struct {
                fn call(_: Workspace, file: azito.Storage) !void {
                    try file.lock(.shared);
                    try file.unlock(.shared);
                }
            }.call, .{opened.file});
            try expectOwnLocks(space, shared_lock);
            try opened.file.unlock(.none);
            try expectOwnLocks(space, no_locks);
        }
    }.run);
}

test "lock: isReserved sees only a lock that another process has on RESERVED" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            try createTable(space, sqlite3);
            var opened: Opened = undefined;
            try opened.init(space);
            defer opened.deinit();
            try testing.expect(!try opened.file.isReserved());
            for ([_]struct { []const u8, bool }{
                .{ "BEGIN; SELECT * FROM t WHERE x = 0;", false },
                .{ "BEGIN IMMEDIATE;", true },
                .{ "BEGIN EXCLUSIVE;", true },
            }) |case| {
                try (Holder{ .sqlite3 = .{ sqlite3, case[0] } }).during(space, struct {
                    fn call(_: Workspace, file: azito.Storage, expected: bool) !void {
                        try testing.expectEqual(expected, try file.isReserved());
                    }
                }.call, .{ opened.file, case[1] });
            }
            try testing.expect(!try opened.file.isReserved());
        }
    }.run);
}

test "lock: the azito commands read beside a reserved lock and refuse a file that is being written" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            try createTable(space, sqlite3);
            const busy = "azito: db: another program is writing to the file; try again later\n";
            try (Holder{ .sqlite3 = .{ sqlite3, "BEGIN IMMEDIATE;" } }).during(space, expectCommands, .{ .{ "t\n", "1\n2\n", "" }, "", 0 });
            try (Holder{ .sqlite3 = .{ sqlite3, "BEGIN EXCLUSIVE;" } }).during(space, expectCommands, .{ .{ "", "", "" }, busy, 2 });
        }

        fn expectCommands(space: Workspace, stdouts: [3][]const u8, stderr: []const u8, code: u8) !void {
            const path = try std.Io.Dir.cwd().realPathFileAlloc(space.io, options.azito, space.gpa);
            defer space.gpa.free(path);
            for ([_][]const []const u8{ &.{ path, "tables", "db" }, &.{ path, "dump", "db", "t" }, &.{ path, "check", "db" } }, stdouts) |argv, stdout| {
                const result = try child.run(space.gpa, space.io, .{ .argv = argv, .cwd = space.dir });
                defer result.deinit(space.gpa);
                try testing.expectEqualStrings(stderr, result.stderr);
                try testing.expectEqualStrings(stdout, result.stdout);
                try testing.expectEqual(std.process.Child.Term{ .exited = code }, result.term);
            }
        }
    }.run);
}

/// Adds up the integers in the first column of every row of `table`.
fn sumRows(table: azito.database.Table) !i64 {
    var cursor = try table.cursor();
    defer cursor.deinit();
    var sum: i64 = 0;
    var found = try cursor.first();
    while (found) : (found = try cursor.next()) sum += (try cursor.readRow())[0].integer;
    return sum;
}

test "lock: a database that stays open reads what sqlite3 committed between two cursors" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            try createTable(space, sqlite3);
            var opened: Opened = undefined;
            try opened.init(space);
            defer opened.deinit();
            const db: *azito.Database = try .open(space.gpa, opened.file, .{});
            defer db.close();
            const table = try db.table("t");
            try testing.expectEqual(3, try sumRows(table));
            for ([_][]const u8{
                "UPDATE t SET x = x + 10;",
                // The root changes from a leaf to an interior page, and the file grows.
                "WITH RECURSIVE n(i) AS (VALUES (1) UNION ALL SELECT i + 1 FROM n WHERE i < 5000) INSERT INTO t SELECT i FROM n;",
                "DELETE FROM t WHERE x % 3 = 0;",
                "DELETE FROM t; INSERT INTO t VALUES (7);",
            }) |sql| {
                errdefer std.debug.print("{s}\n", .{sql});
                const command = try std.mem.concat(space.gpa, u8, &.{ sql, " SELECT sum(x) FROM t;" });
                defer space.gpa.free(command);
                const actual = try sqlite3.run(space, "db", &.{command}, .{});
                defer actual.deinit(space.gpa);
                try testing.expectEqualStrings("", actual.stderr);
                const expected = try std.fmt.parseInt(i64, std.mem.trim(u8, actual.stdout, "\r\n"), 10);
                try testing.expectEqual(expected, try sumRows(table));
                try expectOwnLocks(space, no_locks);
            }
        }
    }.run);
}

test "lock: a database that stays open refuses to read after sqlite3 moved or replaced a table" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            try expectAnswer(space, sqlite3, &.{"CREATE TABLE gone(x); CREATE TABLE t(x); INSERT INTO t VALUES (1), (2);"}, "");
            var opened: Opened = undefined;
            try opened.init(space);
            defer opened.deinit();
            for ([_][]const u8{
                "DROP TABLE gone; VACUUM;",
                "ALTER TABLE t RENAME TO old; CREATE TABLE t(x); INSERT INTO t VALUES (3);",
                "PRAGMA page_size = 512; VACUUM;",
            }) |sql| {
                errdefer std.debug.print("{s}\n", .{sql});
                const db: *azito.Database = try .open(space.gpa, opened.file, .{});
                defer db.close();
                const table = try db.table("t");
                _ = try sumRows(table);
                try expectAnswer(space, sqlite3, &.{sql}, "");
                try testing.expectError(error.SchemaChanged, table.cursor());
                // Refusing leaves no lock behind.
                try expectOwnLocks(space, no_locks);
            }
            // Opening it again makes it readable.
            const db: *azito.Database = try .open(space.gpa, opened.file, .{});
            defer db.close();
            try testing.expectEqual(3, try sumRows(try db.table("t")));
        }
    }.run);
}

/// Checks that the journal of `db` has the magic number that SQLite uses.
fn expectJournalMagic(space: Workspace) !void {
    var buffer: [8]u8 = undefined;
    try testing.expectEqualStrings("\xd9\xd5\x05\xf9\x20\xa1\x63\xd7", try space.dir.readFile(space.io, "db-journal", &buffer));
}

/// Checks that every command gives no answer and ends with `message`.
fn expectRefused(space: Workspace, message: []const u8) !void {
    try expectJournalMagic(space);
    const path = try std.Io.Dir.cwd().realPathFileAlloc(space.io, options.azito, space.gpa);
    defer space.gpa.free(path);
    for ([_][]const []const u8{ &.{ path, "tables", "db" }, &.{ path, "dump", "db", "t" }, &.{ path, "check", "db" } }) |argv| {
        const result = try child.run(space.gpa, space.io, .{ .argv = argv, .cwd = space.dir });
        defer result.deinit(space.gpa);
        try testing.expectEqualStrings(message, result.stderr);
        try testing.expectEqualStrings("", result.stdout);
        try testing.expectEqual(std.process.Child.Term{ .exited = 2 }, result.term);
    }
}

test "lock: the azito commands read while sqlite3 writes with a journal, are busy once it changes the file, and tell only a journal left behind apart" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            try createTable(space, sqlite3);
            const busy = "azito: db: another program is writing to the file; try again later\n";
            const insert = "WITH RECURSIVE n(i) AS (VALUES (1) UNION ALL SELECT i + 1 FROM n WHERE i < 20000) INSERT INTO t SELECT i FROM n;";
            // Holds only the RESERVED lock, so the shared lock can still be taken. It does not wait for sync, so it writes the magic number at once.
            const reserve = "PRAGMA synchronous = OFF; BEGIN IMMEDIATE; INSERT INTO t VALUES (3);";
            try (Holder{ .sqlite3 = .{ sqlite3, reserve } }).during(space, expectCommitted, .{sqlite3});
            // The cache has spilled, so it has started to change the main file. Even the shared lock cannot be taken.
            const spill = "PRAGMA cache_size = 5; PRAGMA cache_spill = 5; BEGIN IMMEDIATE; " ++ insert;
            try (Holder{ .sqlite3 = .{ sqlite3, spill } }).during(space, expectRefused, .{busy});

            // Leaves the journal of a connection that vanished in the middle of writing.
            const crash = try sqlite3.run(space, "db", &.{ "PRAGMA cache_size = 5; PRAGMA cache_spill = 5; BEGIN IMMEDIATE; " ++ insert, ".shell kill -9 $PPID" }, .{});
            defer crash.deinit(space.gpa);
            try testing.expect(!crash.term.success());
            try expectRefused(space, "azito: db: an unfinished write is left in the -journal file; open the database with sqlite3 and read from it to undo the write, for example with PRAGMA schema_version\n");
        }

        /// Checks that every command reads only the two committed rows, as the real sqlite3 does.
        fn expectCommitted(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            try expectJournalMagic(space);
            try expectAnswer(space, sqlite3, &.{"SELECT x FROM t;"}, "1\n2\n");
            try expectCommand(space, &.{ "tables", "db" }, "t\n", "", 0);
            try expectCommand(space, &.{ "dump", "db", "t" }, "1\n2\n", "", 0);
            try expectCommand(space, &.{ "check", "db" }, "", "", 0);
        }
    }.run);
}

test "lock: a WAL database that stays open reads checkpointed rows even when the header is the same" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            try expectAnswer(space, sqlite3, &.{"PRAGMA journal_mode = WAL; CREATE TABLE t(x); INSERT INTO t VALUES (1), (2);"}, "wal\n");
            var opened: Opened = undefined;
            try opened.init(space);
            defer opened.deinit();
            const db: *azito.Database = try .open(space.gpa, opened.file, .{});
            defer db.close();
            const table = try db.table("t");
            try testing.expectEqual(3, try sumRows(table));

            var before: [azito.header.len]u8 = undefined;
            try testing.expectEqual(before.len, try opened.file.readAt(&before, 0));
            try expectAnswer(space, sqlite3, &.{"UPDATE t SET x = x + 10; PRAGMA wal_checkpoint(TRUNCATE);"}, "0|0|0\n");
            var after: [azito.header.len]u8 = undefined;
            try testing.expectEqual(after.len, try opened.file.readAt(&after, 0));
            // Make sure that this is a case where the header does not show the change.
            try testing.expectEqualSlices(u8, &before, &after);
            try testing.expectEqual(23, try sumRows(table));
        }
    }.run);
}

/// Opens `path` with an `OsStorage` other than the one of `db`. `files` must not move until it is closed.
const Second = struct {
    clock: azito.ManualClock = .{},
    prng: std.Random.DefaultPrng = .init(0),
    files: azito.OsStorage = undefined,

    fn open(self: *Second, space: Workspace, path: []const u8, writable: bool) !azito.Storage {
        self.files = .init(space.gpa, space.io, space.dir, path, self.clock.clock(), self.prng.random());
        return if (writable) self.files.open() else self.files.openReadOnly();
    }
};

test "lock: closing a second storage of the same file keeps the shared lock of the first" {
    try workspace.run(testing.allocator, testing.io, struct {
        fn run(space: Workspace) !void {
            try space.dir.writeFile(space.io, .{ .sub_path = "db", .data = "" });
            try space.dir.symLink(space.io, "db", "link", .{});
            try space.dir.hardLink("db", space.dir, "hard", space.io, .{});
            var opened: Opened = undefined;
            try opened.init(space);
            defer opened.deinit();
            for ([_][]const u8{ "db", "link", "hard" }) |path| {
                for ([_]bool{ false, true }) |writable| {
                    errdefer std.debug.print("{s}, writable: {}\n", .{ path, writable });
                    var second: Second = .{};
                    // One handle opened before the lock was taken, and one opened after.
                    const early = try second.open(space, path, writable);
                    try opened.file.lock(.shared);
                    early.close();
                    try expectOwnLocks(space, shared_lock);
                    const late = try second.open(space, path, writable);
                    try late.lock(.shared);
                    late.close();
                    try expectOwnLocks(space, shared_lock);
                    try opened.file.unlock(.none);
                    try expectOwnLocks(space, no_locks);
                }
            }
        }
    }.run, .{});
}

test "lock: the shared lock lasts until the last of two storages lets go of it" {
    try workspace.run(testing.allocator, testing.io, struct {
        fn run(space: Workspace) !void {
            try space.dir.writeFile(space.io, .{ .sub_path = "db", .data = "" });
            var opened: Opened = undefined;
            try opened.init(space);
            defer opened.deinit();
            var second: Second = .{};
            const other = try second.open(space, "db", false);
            try opened.file.lock(.shared);
            try other.lock(.shared);
            try opened.file.unlock(.none);
            try expectOwnLocks(space, shared_lock);
            // The handle is still in use, but nobody holds the lock any more.
            other.close();
            try expectOwnLocks(space, no_locks);
        }
    }.run, .{});
}

test "lock: databases that other threads open and close do not drop the lock of a cursor" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            try createTable(space, sqlite3);
            var opened: Opened = undefined;
            try opened.init(space);
            defer opened.deinit();
            const db: *azito.Database = try .open(space.gpa, opened.file, .{});
            defer db.close();
            {
                var cursor = try (try db.table("t")).cursor();
                defer cursor.deinit();
                var results: [4]anyerror!void = @splat({});
                {
                    var threads: [results.len]std.Thread = undefined;
                    var started: usize = 0;
                    defer for (threads[0..started]) |thread| thread.join();
                    for (&threads, &results) |*thread, *result| {
                        thread.* = try std.Thread.spawn(.{}, readMany, .{ space, result });
                        started += 1;
                    }
                    // The lock stays while the threads run and after they end.
                    for (0..5) |_| try expectOwnLocks(space, shared_lock);
                }
                for (results) |result| try result;
                try expectOwnLocks(space, shared_lock);
            }
            try expectOwnLocks(space, no_locks);
        }

        fn readMany(space: Workspace, result: *anyerror!void) void {
            result.* = for (0..50) |i| {
                // Read-only handles are shared with `opened`. Mix in writable ones, so that some handles really get closed.
                readOnce(space, i % 2 == 0) catch |err| break err;
            } else {};
        }

        fn readOnce(space: Workspace, writable: bool) !void {
            var second: Second = .{};
            const file = try second.open(space, "db", writable);
            defer file.close();
            const db: *azito.Database = try .open(space.gpa, file, .{});
            defer db.close();
            try testing.expectEqual(3, try sumRows(try db.table("t")));
        }
    }.run);
}

/// Makes a WAL `db` with a table `t` of two rows. The connection is closed, so neither `-wal` nor `-shm` remains.
fn createWalTable(space: Workspace, sqlite3: oracle.Sqlite3) !void {
    try expectAnswer(space, sqlite3, &.{"PRAGMA journal_mode = WAL; CREATE TABLE t(x); INSERT INTO t VALUES (1), (2);"}, "wal\n");
}

const exclusive_lock =
    \\0x40000000:1 write 0x40000000:1 pid PID
    \\0x40000001:1 none
    \\0x40000002:510 write 0x40000002:510 pid PID
    \\
;

/// Reads `db` with the command in a child process, and checks stdout, stderr and the exit code.
fn expectCommand(space: Workspace, args: []const []const u8, stdout: []const u8, stderr: []const u8, code: u8) !void {
    const path = try std.Io.Dir.cwd().realPathFileAlloc(space.io, options.azito, space.gpa);
    defer space.gpa.free(path);
    const argv = try std.mem.concat(space.gpa, []const u8, &.{ &.{path}, args });
    defer space.gpa.free(argv);
    const result = try child.run(space.gpa, space.io, .{ .argv = argv, .cwd = space.dir });
    defer result.deinit(space.gpa);
    try testing.expectEqualStrings(stderr, result.stderr);
    try testing.expectEqualStrings(stdout, result.stdout);
    try testing.expectEqual(std.process.Child.Term{ .exited = code }, result.term);
}

test "lock: azito refuses a WAL database while a sqlite3 connection that ran a statement stays open" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            try createWalTable(space, sqlite3);
            var opened: Opened = undefined;
            try opened.init(space);
            defer opened.deinit();
            const db: *azito.Database = try .open(space.gpa, opened.file, .{});
            defer db.close();
            const table = try db.table("t");
            for ([_]struct { []const u8, bool }{
                // If the connection only reads, `-wal` stays empty, and only the locks on `-shm` show that it is there.
                .{ "SELECT count(*) FROM t;", true },
                .{ "INSERT INTO t VALUES (3);", false },
                .{ "INSERT INTO t VALUES (4); PRAGMA wal_checkpoint(TRUNCATE);", true },
            }) |case| {
                errdefer std.debug.print("{s}\n", .{case[0]});
                try (Holder{ .sqlite3 = .{ sqlite3, case[0] } }).during(space, expectWalMode, .{ opened.file, table, case[1] });
            }
            // Once the connection closes, the same handle can read.
            try testing.expectEqual(10, try sumRows(table));
            try expectOwnLocks(space, no_locks);
        }

        fn expectWalMode(space: Workspace, file: azito.Storage, table: azito.database.Table, is_wal_empty: bool) !void {
            try testing.expectEqual(is_wal_empty, (try space.dir.statFile(space.io, "db-wal", .{})).size == 0);
            try testing.expectError(error.WalMode, table.cursor());
            try testing.expectError(error.WalMode, azito.Database.open(space.gpa, file, .{}));
            var report: azito.read_start.Report = .{};
            try testing.expectError(error.WalMode, azito.check.check(space.gpa, file, &report));
            const result = try runProbe(space, &ranges);
            defer result.deinit(space.gpa);
            var buffer: [20]u8 = undefined;
            const own = try std.fmt.bufPrint(&buffer, "pid {d}\n", .{std.posix.system.getpid()});
            try testing.expect(std.mem.find(u8, result.stdout, own) == null);
            const refused = if (is_wal_empty)
                "azito: db: another program has the file open in WAL mode, or its -wal file is not empty; close that program, or run PRAGMA wal_checkpoint(TRUNCATE) with sqlite3 first\n"
            else
                "azito: db: changes are left in the -wal file; run PRAGMA wal_checkpoint(TRUNCATE) with sqlite3 first\n";
            for ([_][]const []const u8{ &.{ "tables", "db" }, &.{ "dump", "db", "t" }, &.{ "check", "db" } }) |args| {
                try expectCommand(space, args, "", refused, 2);
            }
        }
    }.run);
}

test "lock: while azito reads a WAL database, a new sqlite3 connection finds it locked" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            try createWalTable(space, sqlite3);
            var opened: Opened = undefined;
            try opened.init(space);
            defer opened.deinit();
            const db: *azito.Database = try .open(space.gpa, opened.file, .{});
            defer db.close();
            try expectOwnLocks(space, no_locks);
            const table = try db.table("t");
            const statements = [_][]const u8{ "SELECT count(*) FROM t;", "INSERT INTO t VALUES (3);" };
            {
                var cursor = try table.cursor();
                defer cursor.deinit();
                try testing.expect(!db.mayRaceWithWal());
                try testing.expect(try cursor.first());
                try expectOwnLocks(space, exclusive_lock);
                for (statements) |sql| {
                    const result = try sqlite3.run(space, "db", &.{sql}, .{});
                    defer result.deinit(space.gpa);
                    try testing.expectEqualStrings("", result.stdout);
                    try testing.expect(std.mem.find(u8, result.stderr, "database is locked") != null);
                    try testing.expect(!result.term.success());
                }
                try testing.expect(try cursor.next());
                try testing.expect(!try cursor.next());
                try expectOwnLocks(space, exclusive_lock);
            }
            try expectOwnLocks(space, no_locks);
            try expectAnswer(space, sqlite3, &statements, "2\n");
            try testing.expectEqual(6, try sumRows(table));
        }
    }.run);
}

test "lock: an exclusive lock that cannot be taken leaves only the locks that were there" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            try createTable(space, sqlite3);
            for ([_]bool{ false, true }) |writable| {
                var second: Second = .{};
                const file = try second.open(space, "db", writable);
                defer file.close();
                // While the other process reads, PENDING can be taken, and then the SHARED range is refused.
                const reader: Holder = .{ .sqlite3 = .{ sqlite3, "BEGIN; SELECT * FROM t;" } };
                const others_only = "0x40000000:1 none\n0x40000001:1 none\n";
                try reader.during(space, expectBusyExclusive, .{ file, others_only });
                try expectOwnLocks(space, no_locks);
                try file.lock(.shared);
                try reader.during(space, expectBusyExclusive, .{ file, others_only });
                try expectOwnLocks(space, shared_lock);
                // Refused at PENDING.
                try (Holder{ .range = ranges[0] }).during(space, expectBusyExclusive, .{ file, "0x40000000:1 write" });
                try expectOwnLocks(space, shared_lock);

                try file.lock(.exclusive);
                try expectOwnLocks(space, exclusive_lock);
                try file.unlock(.shared);
                try expectOwnLocks(space, shared_lock);
                try file.unlock(.none);
                try expectOwnLocks(space, no_locks);
            }
        }

        fn expectBusyExclusive(space: Workspace, file: azito.Storage, expected: []const u8) !void {
            try testing.expectError(error.Busy, file.lock(.exclusive));
            const result = try runProbe(space, &ranges);
            defer result.deinit(space.gpa);
            try testing.expect(std.mem.startsWith(u8, result.stdout, expected));
        }
    }.run);
}

test "lock: another storage of the same process also keeps a WAL database from being read" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            try createWalTable(space, sqlite3);
            var opened: Opened = undefined;
            try opened.init(space);
            defer opened.deinit();
            for ([_]bool{ false, true }) |writable| {
                var second: Second = .{};
                const other = try second.open(space, "db", writable);
                defer other.close();
                // The other handle holds the shared lock.
                try other.lock(.shared);
                try testing.expectError(error.Busy, azito.Database.open(space.gpa, opened.file, .{}));
                try expectOwnLocks(space, shared_lock);
                try other.unlock(.none);
                // The other handle holds the exclusive lock.
                const db: *azito.Database = try .open(space.gpa, opened.file, .{});
                defer db.close();
                const table = try db.table("t");
                {
                    var cursor = try table.cursor();
                    defer cursor.deinit();
                    for ([_]azito.Storage.LockLevel{ .shared, .exclusive }) |level| try testing.expectError(error.Busy, other.lock(level));
                    try testing.expectError(error.Busy, azito.Database.open(space.gpa, other, .{}));
                    // Closing the refused handle does not drop the lock.
                    var third: Second = .{};
                    const late = try third.open(space, "db", !writable);
                    try testing.expectError(error.Busy, late.lock(.shared));
                    late.close();
                    try expectOwnLocks(space, exclusive_lock);
                }
                try expectOwnLocks(space, no_locks);
                try other.lock(.shared);
                try other.unlock(.none);
            }
        }
    }.run);
}

test "lock: a WAL database that cannot be written is read under the shared lock and marked" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            try createWalTable(space, sqlite3);
            try space.dir.setFilePermissions(space.io, "db", .fromMode(0o444), .{});
            // root can open a file for writing even without the permission.
            const is_writable = if (space.dir.openFile(space.io, "db", .{ .mode = .read_write })) |file| writable: {
                file.close(space.io);
                break :writable true;
            } else |err| if (err == error.AccessDenied) false else return err;
            var opened: Opened = undefined;
            try opened.init(space);
            defer opened.deinit();
            const db: *azito.Database = try .open(space.gpa, opened.file, .{});
            defer db.close();
            try testing.expectEqual(!is_writable, db.mayRaceWithWal());
            const table = try db.table("t");
            {
                var cursor = try table.cursor();
                defer cursor.deinit();
                try testing.expectEqual(!is_writable, db.mayRaceWithWal());
                try expectOwnLocks(space, if (is_writable) exclusive_lock else shared_lock);
            }
            try testing.expectEqual(3, try sumRows(table));
            try expectOwnLocks(space, no_locks);
            try expectSound(space, opened.file, !is_writable);
            const warning = if (is_writable) "" else "azito: db: warning: the file is in WAL mode and cannot be opened for writing, so it was not locked; the output is wrong if another program changed the file meanwhile\n";
            try expectCommand(space, &.{ "dump", "db", "t" }, "1\n2\n", warning, 0);
            try expectCommand(space, &.{ "check", "db" }, "", warning, 0);

            // Once the file is writable, even the same handle takes the exclusive lock, and the mark is gone.
            try space.dir.setFilePermissions(space.io, "db", .fromMode(0o644), .{});
            try testing.expectEqual(3, try sumRows(table));
            try testing.expect(!db.mayRaceWithWal());
            try expectSound(space, opened.file, false);
        }

        fn expectSound(space: Workspace, file: azito.Storage, may_race: bool) !void {
            var report: azito.read_start.Report = .{ .may_race_with_wal = !may_race };
            const problems = try azito.check.check(space.gpa, file, &report);
            defer space.gpa.free(problems);
            try testing.expectEqual(0, problems.len);
            try testing.expectEqual(may_race, report.may_race_with_wal);
            try expectOwnLocks(space, no_locks);
        }
    }.run);
}

test "lock: a journal is hot only after its writer is gone" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            try createTable(space, sqlite3);
            var opened: Opened = undefined;
            try opened.init(space);
            defer opened.deinit();
            const db: *azito.Database = try .open(space.gpa, opened.file, .{});
            defer db.close();
            const table = try db.table("t");
            // There is a RESERVED lock, and the main file has not changed yet. It does not wait for sync, so it writes the magic number at once.
            const write = "PRAGMA synchronous = OFF; BEGIN IMMEDIATE; UPDATE t SET x = x + 10;";
            try (Holder{ .sqlite3 = .{ sqlite3, write } }).during(space, struct {
                fn call(inner: Workspace, file: azito.Storage, held: azito.database.Table) !void {
                    try expectJournalMagic(inner);
                    try testing.expectEqual(3, try sumRows(held));
                    var report: azito.read_start.Report = .{};
                    const problems = try azito.check.check(inner.gpa, file, &report);
                    defer inner.gpa.free(problems);
                    try testing.expectEqual(0, problems.len);
                }
            }.call, .{ opened.file, table });

            const crash = try sqlite3.run(space, "db", &.{ write, ".shell kill -9 $PPID" }, .{});
            defer crash.deinit(space.gpa);
            try expectJournalMagic(space);
            try testing.expectError(error.HotJournal, table.cursor());
            try testing.expectError(error.HotJournal, azito.Database.open(space.gpa, opened.file, .{}));
            var report: azito.read_start.Report = .{};
            try testing.expectError(error.HotJournal, azito.check.check(space.gpa, opened.file, &report));
            try expectOwnLocks(space, no_locks);
            // Once the real sqlite3 has cleaned up, the same handle can read.
            try expectAnswer(space, sqlite3, &.{"SELECT sum(x) FROM t;"}, "3\n");
            try testing.expectEqual(3, try sumRows(table));
        }
    }.run);
}
