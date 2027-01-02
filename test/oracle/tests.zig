//! Tests of the base that the oracle tests are built on.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const testing = std.testing;
const child = @import("child.zig");
const dump = @import("dump.zig");
const fake_sqlite3 = @import("fake.zig");
const oracle = @import("sqlite3.zig");
const preflight = @import("preflight.zig");
const workspace = @import("workspace.zig");
const Workspace = workspace.Workspace;

test {
    _ = dump;
    _ = oracle;
    _ = @import("aggregate_tests.zig");
    _ = @import("arithmetic_tests.zig");
    _ = @import("check_tests.zig");
    _ = @import("compare_tests.zig");
    _ = @import("compound_tests.zig");
    _ = @import("subquery_tests.zig");
    _ = @import("convert_tests.zig");
    _ = @import("cursor_tests.zig");
    _ = @import("data_gen_tests.zig");
    _ = @import("database_tests.zig");
    _ = @import("definition_tests.zig");
    _ = @import("evaluate_tests.zig");
    _ = @import("fixtures_tests.zig");
    _ = @import("functions_tests.zig");
    _ = @import("group_tests.zig");
    _ = @import("header_tests.zig");
    _ = @import("index_cursor_tests.zig");
    _ = @import("interrupted_tests.zig");
    _ = @import("like_tests.zig");
    _ = @import("open_row.zig");
    _ = @import("overflow_tests.zig");
    _ = @import("page_shape_tests.zig");
    _ = @import("page_walk_tests.zig");
    _ = @import("pager_tests.zig");
    _ = @import("query_gen.zig");
    _ = @import("query_tests.zig");
    _ = @import("record_tests.zig");
    _ = @import("resolve_tests.zig");
    _ = @import("schema_gen_tests.zig");
    _ = @import("schema_tests.zig");
    _ = @import("seeds.zig");
    _ = @import("sql_expression_tests.zig");
    _ = @import("sql_select_tests.zig");
    _ = @import("sql_token_tests.zig");
    _ = @import("statements_tests.zig");
    _ = @import("table_form_tests.zig");
    _ = @import("tree_page_tests.zig");
    _ = @import("variables_tests.zig");
}

test "oracle: a complete sqlite3 passes and every feature is in the table" {
    try oracle.forEach(struct {
        fn run(space: Workspace, real: oracle.Sqlite3) !void {
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            var log: Io.Writer.Allocating = .init(arena.allocator());
            try oracle.checkFeatures(arena.allocator(), space, real, &log.writer);
            for (std.enums.values(oracle.Feature)) |feature| try expectContains(log.written(), feature.label());
            try expectContains(log.written(), "minimum ");
        }
    }.run);
}

test "oracle: each missing feature is named" {
    try oracle.forEach(struct {
        fn run(space: Workspace, real: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const cases = [_]struct { feature: oracle.Feature, prologue: []const u8 }{
                .{ .feature = .version, .prologue = "case \"$*\" in *sqlite_version*) echo 3.37.2; exit 0;; esac" },
                .{ .feature = .dbstat, .prologue = "case \"$*\" in *dbstat*) echo 'no such table: dbstat' >&2; exit 1;; esac" },
                .{ .feature = .dbpage, .prologue = "case \"$*\" in *sqlite_dbpage*) echo 'no such table: sqlite_dbpage' >&2; exit 1;; esac" },
                .{ .feature = .ieee754_to_blob, .prologue = "case \"$*\" in *ieee754*) echo 'no such function' >&2; exit 1;; esac" },
                // A version that skips commands it does not know without failing.
                .{ .feature = .reserve_bytes, .prologue = "case \"$*\" in *filectrl*) exit 0;; esac" },
            };
            comptime std.debug.assert(cases.len == std.enums.values(oracle.Feature).len);
            for (cases) |case| {
                const fake = try fake_sqlite3.create(arena, space, real, case.prologue);
                try clearDatabases(space);
                var log: Io.Writer.Allocating = .init(arena);
                try testing.expectError(error.MissingFeature, oracle.checkFeatures(arena, space, fake, &log.writer));
                // Names only what is missing.
                try expectContains(log.written(), try std.fmt.allocPrint(arena, "is missing: {s}\n", .{case.feature.label()}));
            }
        }
    }.run);
}

test "oracle: a sqlite3 that reserves at least 12 bytes passes" {
    try oracle.forEach(struct {
        fn run(space: Workspace, real: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const fake = try fake_sqlite3.create(arena, space, real,
                \\for arg do
                \\  shift
                \\  if [ "$arg" = ".filectrl reserve_bytes 0" ]; then arg=".filectrl reserve_bytes 12"; fi
                \\  set -- "$@" "$arg"
                \\done
            );
            var log: Io.Writer.Allocating = .init(arena);
            try oracle.checkFeatures(arena, space, fake, &log.writer);
            try expectContains(log.written(), "minimum 12\n");
        }
    }.run);
}

fn clearDatabases(space: Workspace) !void {
    for (std.enums.values(oracle.Feature)) |feature| {
        var buffer: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&buffer, "fake-{t}.db", .{feature});
        space.dir.deleteFile(space.io, name) catch |err| if (err != error.FileNotFound) return err;
    }
}

fn expectContains(text: []const u8, part: []const u8) !void {
    if (std.mem.find(u8, text, part) != null) return;
    std.debug.print("expected to find \"{s}\" in:\n{s}\n", .{ part, text });
    return error.TestExpectedContains;
}

test "oracle: a query that never ends is stopped" {
    try oracle.forEach(struct {
        fn run(space: Workspace, real: oracle.Sqlite3) !void {
            const endless = "WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM n) ";
            // One child that stays silent, and one that keeps writing.
            for ([_][]const u8{ endless ++ "SELECT count(*) FROM n;", endless ++ "SELECT 1 FROM n WHERE x % 1000 = 0;" }) |sql| {
                try testing.expectError(error.Timeout, real.run(space, "db", &.{sql}, .{ .timeout = .fromMilliseconds(300) }));
            }
        }
    }.run);
}

test "oracle: children that resist stopping do not remain" {
    try workspace.run(testing.allocator, testing.io, struct {
        fn run(space: Workspace) !void {
            const scripts = [_][]const u8{
                // A child that ignores SIGTERM, and its grandchild.
                "trap '' TERM; sleep 600 & echo $! > grandchild; echo $$ > child; while :; do sleep 1; done",
                // A child that closes its output and keeps running.
                "exec >&- 2>&-; sleep 600 & echo $! > grandchild; echo $$ > child; while :; do sleep 1; done",
                // A child that ends first and leaves its output to a grandchild.
                "sleep 600 & echo $! > grandchild; echo $$ > child",
            };
            for (scripts) |script| {
                const started = Io.Clock.awake.now(space.io);
                try testing.expectError(error.Timeout, runShell(space, script, .fromMilliseconds(1000)));
                try testing.expect(started.durationTo(Io.Clock.awake.now(space.io)).toSeconds() < 30);
                try expectGone(space, "child");
                try expectGone(space, "grandchild");
            }
        }
    }.run, .{});
}

test "oracle: grandchildren do not outlive a child that ends in time" {
    try workspace.run(testing.allocator, testing.io, struct {
        fn run(space: Workspace) !void {
            const result = try runShell(space, "sleep 600 >/dev/null 2>&1 & echo $! > grandchild; echo out; echo err >&2; exit 3", .fromSeconds(30));
            defer result.deinit(space.gpa);
            try testing.expectEqual(std.process.Child.Term{ .exited = 3 }, result.term);
            try testing.expectEqualStrings("out\n", result.stdout);
            try testing.expectEqualStrings("err\n", result.stderr);
            try expectGone(space, "grandchild");
        }
    }.run, .{});
}

test "oracle: a child that writes too much is stopped" {
    try workspace.run(testing.allocator, testing.io, struct {
        fn run(space: Workspace) !void {
            try testing.expectError(error.StreamTooLong, child.run(space.gpa, space.io, .{
                .argv = &.{ "/bin/sh", "-c", "echo $$ > child; while :; do echo xxxxxxxxxxxxxxxx; done" },
                .cwd = space.dir,
                .output_limit = 1000,
            }));
            try expectGone(space, "child");
        }
    }.run, .{});
}

test "oracle: sqlite3 does not outlive a parent that dies suddenly" {
    try oracle.forEach(struct {
        fn run(space: Workspace, real: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const fake = try fake_sqlite3.create(arena_state.allocator(), space, real, "sleep 600 & echo $! > grandchild; echo $$ > child");

            const parent = try forkParent(space, fake);
            var parent_remains = true;
            defer if (parent_remains) stopParent(parent) catch {}; // Cleans up after a failure. The original error is returned.
            const pid = try waitForPid(space, "child");
            // Do not leave a child that never ends if the watcher did not work.
            errdefer std.posix.kill(-pid, .KILL) catch {};
            try testing.expect(try isRunning(space.io, pid));

            parent_remains = false;
            try stopParent(parent);
            try expectGone(space, "child");
            try expectGone(space, "grandchild");
        }
    }.run);
}

/// Makes a process that asks `sqlite3` a query that never ends and waits for it. Returns its process ID.
fn forkParent(space: Workspace, sqlite3: oracle.Sqlite3) !std.posix.pid_t {
    const rc = std.posix.system.fork();
    switch (std.posix.errno(rc)) {
        .SUCCESS => {},
        else => |err| return std.posix.unexpectedErrno(err),
    }
    if (rc != 0) return @intCast(rc);
    // No other threads exist here, so waiting for a lock inside the original `io` or `gpa` could hang. Make both anew.
    const gpa = std.heap.page_allocator;
    var threaded: Io.Threaded = .init(gpa, .{ .environ = testing.environ });
    const own: Workspace = .{ .gpa = gpa, .io = threaded.io(), .dir = space.dir };
    const endless = "WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM n) SELECT count(*) FROM n;";
    _ = sqlite3.run(own, "db", &.{endless}, .{}) catch {}; // It is stopped before this returns.
    std.process.exit(1);
}

/// Kills the process without letting it clean up, and reaps it.
fn stopParent(pid: std.posix.pid_t) !void {
    try std.posix.kill(pid, .KILL);
    var status: if (builtin.link_libc) c_int else i32 = undefined;
    while (true) switch (std.posix.errno(std.posix.system.waitpid(pid, &status, 0))) {
        .SUCCESS => return,
        .INTR => continue,
        else => |err| return std.posix.unexpectedErrno(err),
    };
}

/// Waits until a process ID is written to the file `name`, and returns it.
fn waitForPid(space: Workspace, name: []const u8) !std.posix.pid_t {
    for (0..1000) |_| {
        var buffer: [32]u8 = undefined;
        const text = space.dir.readFile(space.io, name, &buffer) catch |err| switch (err) {
            error.FileNotFound => "",
            else => |e| return e,
        };
        if (std.mem.cutSuffix(u8, text, "\n")) |digits| return std.fmt.parseInt(std.posix.pid_t, digits, 10);
        try space.io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.ChildNotStarted;
}

fn runShell(space: Workspace, script: []const u8, timeout: Io.Duration) !child.Result {
    return child.run(space.gpa, space.io, .{ .argv = &.{ "/bin/sh", "-c", script }, .cwd = space.dir, .timeout = timeout });
}

/// Checks that the process whose ID is in the file `name` is no longer running.
fn expectGone(space: Workspace, name: []const u8) !void {
    var buffer: [32]u8 = undefined;
    const text = try space.dir.readFile(space.io, name, &buffer);
    const pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, text, "\n"), 10);
    // Reaping the grandchild is the job of init, so wait a little.
    for (0..500) |_| {
        if (!try isRunning(space.io, pid)) return;
        try space.io.sleep(.fromMilliseconds(10), .awake);
    }
    std.debug.print("{s} (pid {d}) is still running\n", .{ name, pid });
    return error.ProcessRemains;
}

fn isRunning(io: Io, pid: std.posix.pid_t) !bool {
    // Under an init that does not reap, a grandchild that ended stays as a zombie.
    if (builtin.os.tag == .linux) {
        var path_buffer: [32]u8 = undefined;
        var buffer: [512]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, "/proc/{d}/stat", .{pid});
        const file = Io.Dir.cwd().openFile(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => |e| return e,
        };
        defer file.close(io);
        // If the process is reaped after the file is opened, this gives ESRCH. The read functions of std do not know that error, so read directly.
        const rc = std.posix.system.read(file.handle, &buffer, buffer.len);
        const stat = switch (std.posix.errno(rc)) {
            .SUCCESS => buffer[0..@intCast(rc)],
            .SRCH => return false,
            else => |err| return std.posix.unexpectedErrno(err),
        };
        const name_end = std.mem.findScalarLast(u8, stat, ')') orelse return error.UnexpectedStat;
        return stat[name_end + 2] != 'Z';
    }
    std.posix.kill(pid, @fromBackingInt(0)) catch |err| switch (err) {
        error.ProcessNotFound => return false,
        else => |e| return e,
    };
    return true;
}

test "oracle: a failed workspace is kept and its location is reported" {
    var log: Io.Writer.Allocating = .init(testing.allocator);
    defer log.deinit();
    const Body = struct {
        fn run(space: Workspace, fail: bool, path: *[Io.Dir.max_path_bytes]u8, len: *usize) !void {
            try space.dir.writeFile(space.io, .{ .sub_path = "db", .data = "content" });
            len.* = try space.dir.realPath(space.io, path);
            if (fail) return error.Expected;
        }
    };
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    var len: usize = 0;
    const cwd = Io.Dir.cwd();

    try testing.expectError(error.Expected, workspace.runReporting(testing.allocator, testing.io, &log.writer, Body.run, .{ true, &buffer, &len }));
    {
        const path = buffer[0..len];
        try expectContains(log.written(), path);
        var kept = try cwd.openDir(testing.io, path, .{});
        defer kept.close(testing.io);
        try kept.access(testing.io, "db", .{});
    }
    try cwd.deleteTree(testing.io, buffer[0..len]);

    log.clearRetainingCapacity();
    try workspace.runReporting(testing.allocator, testing.io, &log.writer, Body.run, .{ false, &buffer, &len });
    try testing.expectError(error.FileNotFound, cwd.access(testing.io, buffer[0..len], .{}));
    try testing.expectEqualStrings("", log.written());
}

test "oracle: the preflight writes the table and the kept folder before an unusual error" {
    try oracle.forEach(struct {
        fn run(space: Workspace, real: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            // This answers without making a file, so reading the header ends with an error other than a missing feature.
            const fake = try fake_sqlite3.create(arena, space, real, "case \"$*\" in *filectrl*) echo 0; echo 0; exit 0;; esac");
            const variable = try std.fmt.allocPrintSentinel(arena, "AZITO_SQLITE3={s}", .{fake.path}, 0);
            const environ: std.process.Environ = .{ .block = .{ .slice = &.{variable.ptr} } };

            {
                var file = try space.dir.createFile(space.io, "report", .{});
                defer file.close(space.io);
                try testing.expectError(error.FileNotFound, preflight.report(testing.allocator, arena, space.io, environ, file));
            }
            const text = try space.dir.readFileAlloc(space.io, "report", arena, .unlimited);
            for ([_]oracle.Feature{ .version, .dbstat, .dbpage, .ieee754_to_blob }) |feature| {
                try expectContains(text, feature.label());
            }
            const marker = "failed with FileNotFound; files are kept in ";
            try expectContains(text, marker);
            const kept = std.mem.trimEnd(u8, text[std.mem.find(u8, text, marker).? + marker.len ..], "\n");
            try Io.Dir.cwd().access(space.io, kept, .{});
            try Io.Dir.cwd().deleteTree(space.io, kept);
        }
    }.run);
}

/// Makes a new database, and runs `commands` in order.
fn createDatabase(space: Workspace, sqlite3: oracle.Sqlite3, name: []const u8, commands: []const []const u8) !void {
    const result = try sqlite3.run(space, name, commands, .{});
    defer result.deinit(space.gpa);
    if (result.term.success()) return;
    std.debug.print("cannot create {s}: {s}\n", .{ name, result.stderr });
    return error.CannotCreateDatabase;
}

/// Checks that the dump of `table` is the same as `expected`.
fn expectDump(space: Workspace, sqlite3: oracle.Sqlite3, database: []const u8, table: []const u8, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var log: Io.Writer.Allocating = .init(arena.allocator());
    errdefer std.debug.print("{s}", .{log.written()});
    const actual = try dump.dumpTable(arena.allocator(), space, sqlite3, database, table, &log.writer);
    try dump.compare(expected, actual, &log.writer);
}

test "oracle: a dump has every type in the fixed form" {
    try oracle.forEach(struct {
        fn run(space: Workspace, real: oracle.Sqlite3) !void {
            try createDatabase(space, real, "db", &.{
                "CREATE TABLE t(a, b);",
                // Insert out of rowid order.
                "INSERT INTO t(rowid, a, b) VALUES (7, NULL, 'last');",
                "INSERT INTO t(rowid, a, b) VALUES (-3, 0, -9223372036854775808);",
                "INSERT INTO t(rowid, a, b) VALUES (1, 9223372036854775807, 1.0);",
                "INSERT INTO t(rowid, a, b) VALUES (2, -0.1, 9e999);",
                // The separator, a newline, a NUL and a character outside ASCII.
                "INSERT INTO t(rowid, a, b) VALUES (3, 'a|b' || char(10) || 'あ', CAST(x'610062' AS TEXT));",
                "INSERT INTO t(rowid, a, b) VALUES (4, x'00ff7c0a', x'31');",
                "INSERT INTO t(rowid, a, b) VALUES (5, '', x'');",
                "INSERT INTO t(rowid, a, b) VALUES (6, '1', 1);",
            });
            try expectDump(space, real, "db", "t",
                \\-3|integer:0|integer:-9223372036854775808
                \\1|integer:9223372036854775807|real:3FF0000000000000
                \\2|real:BFB999999999999A|real:7FF0000000000000
                \\3|text:617C620AE38182|text:610062
                \\4|blob:00FF7C0A|blob:31
                \\5|text:|blob:
                \\6|text:31|integer:1
                \\7|null|text:6C617374
                \\
            );
        }
    }.run);
}

test "oracle: a dump copes with odd names and other encodings" {
    try oracle.forEach(struct {
        fn run(space: Workspace, real: oracle.Sqlite3) !void {
            try createDatabase(space, real, "db", &.{
                "PRAGMA encoding = 'UTF-16le';",
                "CREATE TABLE \"it's \"\"odd\"\"\"(\"RowId\", \"a\"\"b\nあ\", twice AS (\"RowId\" * 2));",
                "INSERT INTO \"it's \"\"odd\"\"\"(_rowid_, \"RowId\", \"a\"\"b\nあ\") VALUES (5, 9, 'x');",
                "CREATE TABLE empty(x);",
            });
            try expectDump(space, real, "db", "it's \"odd\"", "5|integer:9|text:7800|integer:18\n");
            try expectDump(space, real, "db", "empty", "");
        }
    }.run);
}

test "oracle: a dump keeps every kind of line end in names" {
    try oracle.forEach(struct {
        fn run(space: Workspace, real: oracle.Sqlite3) !void {
            try createDatabase(space, real, "db", &.{
                "CREATE TABLE \"t\r\nu\"(\"a\r\nb\", \"a\nb\", \"a\rb\", \"a\r\r\nb\", \"a\r\n\");",
                "INSERT INTO \"t\r\nu\" VALUES (1, 2, 3, 4, 5), (6, 7, 8, 9, 10);",
                // Not to be confused with a table whose name differs only in the kind of newline.
                "CREATE TABLE \"t\nu\"(x);",
            });
            try expectDump(space, real, "db", "t\r\nu",
                \\1|integer:1|integer:2|integer:3|integer:4|integer:5
                \\2|integer:6|integer:7|integer:8|integer:9|integer:10
                \\
            );
            try expectDump(space, real, "db", "t\nu", "");
        }
    }.run);
}

test "oracle: a dump copes with as many columns as sqlite3 allows" {
    try oracle.forEach(struct {
        fn run(space: Workspace, real: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            // The default limit of SQLite. SQL that reads every column is longer than one argument can be.
            const count = 2000;
            var create: Io.Writer.Allocating = .init(arena);
            var expected: Io.Writer.Allocating = .init(arena);
            try create.writer.writeAll("CREATE TABLE t(");
            try expected.writer.writeAll("1");
            for (0..count) |i| {
                try create.writer.print("{s}a_column_with_a_rather_long_name_{d} DEFAULT {d}", .{ if (i == 0) "" else ", ", i, i });
                try expected.writer.print("|integer:{d}", .{i});
            }
            try create.writer.writeAll(");");
            try expected.writer.writeAll("\n2|null");
            for (1..count) |i| try expected.writer.print("|integer:{d}", .{i});
            try expected.writer.writeAll("\n");
            try createDatabase(space, real, "db", &.{
                create.written(),
                "INSERT INTO t DEFAULT VALUES;",
                "INSERT INTO t(a_column_with_a_rather_long_name_0) VALUES (NULL);",
            });
            try expectDump(space, real, "db", "t", expected.written());
        }
    }.run);
}

test "oracle: a dump of a table without rowid is in the order of the primary key" {
    try oracle.forEach(struct {
        fn run(space: Workspace, real: oracle.Sqlite3) !void {
            try createDatabase(space, real, "db", &.{
                "CREATE TABLE \"it's\"(v, i INTEGER PRIMARY KEY, rowid, _rowid_, oid) WITHOUT ROWID;",
                "INSERT INTO \"it's\" VALUES ('x', 10, 1, 2, 3), (NULL, -1, 4, 5, 6), (2.0, 9, 7, 8, 9);",
                // The primary key has collations and directions that differ from the column declarations.
                "CREATE TABLE mixed(\"a\"\"b\" TEXT COLLATE NOCASE, n, PRIMARY KEY(n DESC, \"a\"\"b\" COLLATE BINARY)) WITHOUT ROWID;",
                "INSERT INTO mixed VALUES ('a', 1), ('B', 1), ('c', 2), ('A', 1);",
                "CREATE TABLE empty(k PRIMARY KEY) WITHOUT ROWID;",
            });
            try expectDump(space, real, "db", "it's",
                \\|null|integer:-1|integer:4|integer:5|integer:6
                \\|real:4000000000000000|integer:9|integer:7|integer:8|integer:9
                \\|text:78|integer:10|integer:1|integer:2|integer:3
                \\
            );
            try expectDump(space, real, "db", "mixed",
                \\|text:63|integer:2
                \\|text:41|integer:1
                \\|text:42|integer:1
                \\|text:61|integer:1
                \\
            );
            try expectDump(space, real, "db", "empty", "");
        }
    }.run);
}

test "oracle: a dump of a database has every table in the order of names" {
    try oracle.forEach(struct {
        fn run(space: Workspace, real: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}", .{log.written()});
            try createDatabase(space, real, "db", &.{
                "CREATE TABLE \"b\nc\"(x);",
                "CREATE TABLE a(k PRIMARY KEY) WITHOUT ROWID;",
                "INSERT INTO a VALUES (2), (1);",
                "INSERT INTO \"b\nc\" VALUES (3);",
                "CREATE VIEW v AS SELECT 1;",
            });
            const schema = try dump.dumpTable(arena, space, real, "db", "sqlite_schema", &log.writer);
            try testing.expectEqual(3, std.mem.countScalar(u8, schema, '\n'));
            const expected = try std.fmt.allocPrint(
                arena,
                "table \"sqlite_schema\"\n{s}table \"a\"\n|integer:1\n|integer:2\ntable \"b\\nc\"\n1|integer:3\n",
                .{schema},
            );
            try dump.compare(expected, try dump.dumpDatabase(arena, space, real, "db", &log.writer), &log.writer);
        }
    }.run);
}

test "oracle: a dump that cannot be made is an error" {
    try oracle.forEach(struct {
        fn run(space: Workspace, real: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var log: Io.Writer.Allocating = .init(arena);
            try createDatabase(space, real, "db", &.{
                "CREATE TABLE hidden(rowid, _rowid_, oid);",
            });
            try testing.expectError(error.NoSuchTable, dump.dumpTable(arena, space, real, "db", "absent", &log.writer));
            try testing.expectError(error.RowidHidden, dump.dumpTable(arena, space, real, "db", "hidden", &log.writer));
            try testing.expectError(error.FileNotFound, dump.dumpTable(arena, space, real, "no-file", "t", &log.writer));
        }
    }.run);
}

test "oracle: one difference between databases fails and shows both lines" {
    try oracle.forEach(struct {
        fn run(space: Workspace, real: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var log: Io.Writer.Allocating = .init(arena);
            const setup = [_][]const u8{ "CREATE TABLE t(a, b);", "INSERT INTO t VALUES (1, 'x'), (2, 'y'), (3, 'z');" };
            try createDatabase(space, real, "one", &setup);
            try createDatabase(space, real, "two", &(setup ++ .{"UPDATE t SET a = 2.0 WHERE rowid = 2;"}));
            const one = try dump.dumpTable(arena, space, real, "one", "t", &log.writer);
            const two = try dump.dumpTable(arena, space, real, "two", "t", &log.writer);
            try dump.compare(one, one, &log.writer);
            try testing.expectEqualStrings("", log.written());

            try testing.expectError(error.DumpMismatch, dump.compare(one, two, &log.writer));
            try testing.expectEqualStrings(
                \\dumps differ at line 2
                \\  expected: 2|integer:2|text:79
                \\  actual: 2|real:4000000000000000|text:79
                \\
            , log.written());
        }
    }.run);
}

test "oracle: dumps of different lengths differ" {
    const cases = [_]struct { expected: []const u8, actual: []const u8, message: []const u8 }{
        .{ .expected = "1|null\n", .actual = "1|null\n2|null\n", .message = "dumps differ at line 2\n  expected: (no more lines)\n  actual: 2|null\n" },
        .{ .expected = "1|null\n", .actual = "", .message = "dumps differ at line 1\n  expected: 1|null\n  actual: (no more lines)\n" },
        .{ .expected = "1|null\n", .actual = "1|null", .message = "dumps differ at line 1\n  expected: 1|null\n  actual: 1|null (no newline at the end)\n" },
    };
    for (cases) |case| {
        var log: Io.Writer.Allocating = .init(testing.allocator);
        defer log.deinit();
        try testing.expectError(error.DumpMismatch, dump.compare(case.expected, case.actual, &log.writer));
        try testing.expectEqualStrings(case.message, log.written());
    }
}

test "oracle: the integrity check passes only on exactly ok" {
    try oracle.forEach(struct {
        fn run(space: Workspace, real: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var log: Io.Writer.Allocating = .init(arena);
            try createDatabase(space, real, "good", &.{ "CREATE TABLE t(a CHECK (a > 0));", "INSERT INTO t VALUES (1);" });
            try dump.checkIntegrity(arena, space, real, "good", &log.writer);
            try testing.expectEqualStrings("", log.written());

            try createDatabase(space, real, "bad", &.{
                "CREATE TABLE t(a CHECK (a > 0));",
                "PRAGMA ignore_check_constraints = ON;",
                "INSERT INTO t VALUES (-1);",
            });
            try testing.expectError(error.IntegrityCheckFailed, dump.checkIntegrity(arena, space, real, "bad", &log.writer));
            try expectContains(log.written(), "CHECK constraint failed in t");

            try testing.expectError(error.FileNotFound, dump.checkIntegrity(arena, space, real, "no-file", &log.writer));

            for ([_][]const u8{ "", "\\n", "OK\\n", "ok \\n", " ok\\n", "ok\\nok\\n", "ok\\nrow 1 missing from index i\\n", "not ok\\n" }) |output| {
                const fake = try fake_sqlite3.create(arena, space, real, try std.fmt.allocPrint(arena, "printf '{s}'; exit 0", .{output}));
                try testing.expectError(error.IntegrityCheckFailed, dump.checkIntegrity(arena, space, fake, "good", &log.writer));
            }
            // Even if it writes `ok`, it does not pass if it ends with a failure.
            const failing = try fake_sqlite3.create(arena, space, real, "echo ok; exit 1");
            try testing.expectError(error.Sqlite3Failed, dump.checkIntegrity(arena, space, failing, "good", &log.writer));
        }
    }.run);
}
