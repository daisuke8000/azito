//! Tests that compare the rows that `azito.cursor` reads and finds with the answers of the real sqlite3.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;
const azito = @import("azito");
const dump = @import("dump.zig");
const fixtures_tests = @import("fixtures_tests.zig");
const oracle = @import("sqlite3.zig");
const Cursor = azito.cursor.Cursor;
const Workspace = @import("workspace.zig").Workspace;

const database = "cursor.db";

/// A table that is at least three pages deep with 512-byte pages. Every third row is deleted, so some rowids remain only in interior pages.
/// Neighboring rowids are at least 1000 apart. The payloads include some that overflow, and values of every type.
const create_deep =
    \\PRAGMA page_size = 512;
    \\CREATE TABLE t(a, b);
    \\WITH RECURSIVE n(i) AS (VALUES (0) UNION ALL SELECT i + 1 FROM n WHERE i < 5999)
    \\ INSERT INTO t(rowid, a, b) SELECT (i - 3000) * 1000003,
    \\ CASE i % 5 WHEN 0 THEN NULL WHEN 1 THEN i * 1000 WHEN 2 THEN i / 7.0 WHEN 3 THEN 'text ' || i ELSE CAST('blob ' || i AS BLOB) END,
    \\ CASE WHEN i % 97 = 0 THEN printf('%.*c', 400 + i % 1500, 'x') ELSE printf('%.*c', i % 90, 'y') END FROM n;
    \\DELETE FROM t WHERE abs(rowid / 1000003) % 3 = 1;
;

/// An open database.
pub const Opened = struct {
    clock: azito.ManualClock,
    prng: std.Random.DefaultPrng,
    /// The open file points to this, so keep it until the file is closed.
    files: azito.OsStorage,
    file: azito.Storage,
    header: azito.header.Header,
    pager: azito.pager.Pager,

    fn init(self: *Opened, space: Workspace) !void {
        return self.open(space, database);
    }

    pub fn open(self: *Opened, space: Workspace, name: []const u8) !void {
        self.clock = .{};
        self.prng = .init(0);
        self.files = .init(space.gpa, space.io, space.dir, name, self.clock.clock(), self.prng.random());
        self.file = try self.files.open();
        errdefer self.file.close();
        self.header = (try azito.header.read(self.file)).?;
        // Room for the depth of a tree and one overflow page.
        self.pager = .init(space.gpa, self.file, self.header, azito.cursor.max_depth + 1);
    }

    pub fn deinit(self: *Opened) void {
        self.pager.deinit();
        self.file.close();
    }

    fn cursor(self: *Opened, root: u32) Cursor {
        return .init(&self.pager, self.header.usableSize(), root);
    }
};

/// Writes the current row as one line, in the same form as `dump.dumpTable`.
fn formatRow(arena: Allocator, gpa: Allocator, cursor: *const Cursor) ![]const u8 {
    const content = try cursor.readContent(gpa);
    defer content.deinit(gpa);
    var line: Io.Writer.Allocating = .init(arena);
    try line.writer.print("{d}", .{cursor.currentRowid()});
    var record: azito.record.Reader = try .init(content.bytes);
    while (try record.next()) |value| {
        try line.writer.writeByte('|');
        try writeValue(&line.writer, value);
    }
    try line.writer.writeByte('\n');
    return line.written();
}

/// Writes a value in the same form as `dump.writeValueSql`.
pub fn writeValue(writer: *Io.Writer, value: azito.record.Value) !void {
    switch (value) {
        .null => try writer.writeAll("null"),
        .integer => |integer| try writer.print("integer:{d}", .{integer}),
        .real => |real| try writer.print("real:{X:0>16}", .{@as(u64, @bitCast(real))}),
        .text => |bytes| try writer.print("text:{X}", .{bytes}),
        .blob => |bytes| try writer.print("blob:{X}", .{bytes}),
    }
}

/// Reads every row of `table` from the front and from the back, and compares them. Returns the number of rows.
/// Use this only for tables whose values come out as they are stored. An `INTEGER PRIMARY KEY` column is stored as NULL.
fn expectSameRows(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, table: []const u8, root: u32, min_depth: usize, log: *Io.Writer) !usize {
    const expected = try dump.dumpTable(arena, space, sqlite3, database, table, log);
    var opened: Opened = undefined;
    try opened.init(space);
    defer opened.deinit();
    var cursor = opened.cursor(root);
    defer cursor.deinit();

    var rows: std.ArrayList([]const u8) = .empty;
    var found = try cursor.first();
    try testing.expect(cursor.path.depth >= min_depth);
    while (found) : (found = try cursor.next()) try rows.append(arena, try formatRow(arena, space.gpa, &cursor));
    try dump.compare(expected, try std.mem.concat(arena, u8, rows.items), log);

    const count = rows.items.len;
    rows.clearRetainingCapacity();
    found = try cursor.last();
    while (found) : (found = try cursor.previous()) try rows.append(arena, try formatRow(arena, space.gpa, &cursor));
    std.mem.reverse([]const u8, rows.items);
    try dump.compare(expected, try std.mem.concat(arena, u8, rows.items), log);
    return count;
}

/// Makes a new `database`.
fn create(space: Workspace, sqlite3: oracle.Sqlite3, sql: []const u8, log: *Io.Writer) !void {
    const created = try sqlite3.run(space, database, &.{sql}, .{});
    defer created.deinit(space.gpa);
    if (created.term.success() and created.stderr.len == 0) return;
    try log.print("cannot create {s}: {s}\n", .{ database, created.stderr });
    return error.CannotCreateDatabase;
}

fn rootPage(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, log: *Io.Writer) !u32 {
    const output = try dump.query(arena, space, sqlite3, database, "SELECT rootpage FROM sqlite_schema WHERE name = 't';", log);
    return std.fmt.parseInt(u32, std.mem.trim(u8, output, "\r\n"), 10);
}

test "cursor: a table at least three pages deep is read in both directions like sqlite3" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}", .{log.written()});
            try create(space, sqlite3, create_deep, &log.writer);
            const root = try rootPage(arena, space, sqlite3, &log.writer);
            try testing.expectEqual(4000, try expectSameRows(arena, space, sqlite3, "t", root, 3, &log.writer));
        }
    }.run);
}

test "cursor: a schema whose first page is interior is read in both directions like sqlite3" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}", .{log.written()});
            const table_count = 500;
            var sql: Io.Writer.Allocating = .init(arena);
            try sql.writer.writeAll("PRAGMA page_size = 512; BEGIN;");
            for (0..table_count) |i| {
                try sql.writer.print("CREATE TABLE a_table_with_quite_a_long_name_{d}(x);", .{i});
            }
            try sql.writer.writeAll("COMMIT;");
            try create(space, sqlite3, sql.written(), &log.writer);
            try testing.expectEqual(table_count, try expectSameRows(arena, space, sqlite3, "sqlite_schema", 1, 3, &log.writer));
        }
    }.run);
}

test "cursor: a schema whose first page has only a right child is read like sqlite3" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}", .{log.written()});
            // The one row that is left fits on any other page, but not on the first page, which is smaller by the 100 bytes of the file header.
            const long_comment: [340]u8 = @splat('x');
            try create(space, sqlite3, try std.fmt.allocPrint(arena,
                \\PRAGMA page_size = 512;
                \\CREATE TABLE dropped(c /*{0s}*/);
                \\CREATE TABLE kept(c /*{0s}*/);
                \\CREATE TABLE small(c);
                \\DROP TABLE dropped;
                \\DROP TABLE small;
            , .{&long_comment}), &log.writer);
            {
                // Check that the file has the intended shape.
                var opened: Opened = undefined;
                try opened.init(space);
                defer opened.deinit();
                const page = try opened.pager.borrow(1);
                defer opened.pager.release(page);
                const tree: azito.tree_page.TreePage = try .init(page, opened.header.usableSize());
                try testing.expectEqual(.table_interior, tree.kind);
                try testing.expectEqual(0, tree.cell_count);
            }
            try testing.expectEqual(1, try expectSameRows(arena, space, sqlite3, "sqlite_schema", 1, 2, &log.writer));
        }
    }.run);
}

test "cursor: the schema of every fixture is read in both directions like sqlite3" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            for (try fixtures_tests.listFixtures(arena)) |fixture| {
                var log: Io.Writer.Allocating = .init(arena);
                errdefer std.debug.print("{s}: {s}\n", .{ fixture.name, log.written() });
                try space.dir.writeFile(space.io, .{ .sub_path = database, .data = try fixture.read(arena, "db") });
                const min_depth: usize = if (std.mem.eql(u8, fixture.name, "first-page-interior")) 2 else 1;
                _ = try expectSameRows(arena, space, sqlite3, "sqlite_schema", 1, min_depth, &log.writer);
            }
        }
    }.run);
}

const seek_count = 10_000;

/// How many rowids one query asks for. The SQL must fit in one command-line argument.
const seek_batch = 2_000;

/// Chooses about equally often an existing row, a neighbor of a row, somewhere in the range, and outside either end.
fn chooseRowid(random: std.Random, rowids: []const i64) i64 {
    const lowest = rowids[0];
    const highest = rowids[rowids.len - 1];
    const existing = rowids[random.uintLessThan(usize, rowids.len)];
    return switch (random.uintLessThan(u8, 6)) {
        0 => existing,
        1 => existing - 1,
        2 => existing + 1,
        3 => random.intRangeAtMost(i64, lowest, highest),
        4 => random.intRangeLessThan(i64, std.math.minInt(i64), lowest),
        5 => random.intRangeAtMost(i64, highest + 1, std.math.maxInt(i64)),
        else => unreachable,
    };
}

test "cursor: 10000 random rowids are found like sqlite3 finds them" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}", .{log.written()});
            try create(space, sqlite3, create_deep, &log.writer);
            const root = try rootPage(arena, space, sqlite3, &log.writer);
            var rowids: std.ArrayList(i64) = .empty;
            var listed = std.mem.tokenizeAny(u8, try dump.query(arena, space, sqlite3, database, "SELECT rowid FROM t ORDER BY rowid;", &log.writer), "\r\n");
            while (listed.next()) |line| try rowids.append(arena, try std.fmt.parseInt(i64, line, 10));

            var opened: Opened = undefined;
            try opened.init(space);
            defer opened.deinit();
            var cursor = opened.cursor(root);
            defer cursor.deinit();
            var prng: std.Random.DefaultPrng = .init(24);
            var seen: std.EnumMap(azito.cursor.Found, usize) = .initFull(0);
            for (0..seek_count / seek_batch) |_| {
                var sql: Io.Writer.Allocating = .init(arena);
                var actual: Io.Writer.Allocating = .init(arena);
                try sql.writer.writeAll("WITH w(i, r) AS (VALUES ");
                for (0..seek_batch) |i| {
                    const wanted = chooseRowid(prng.random(), rowids.items);
                    try sql.writer.print("{s}({d},{d})", .{ if (i == 0) "" else ",", i, wanted });
                    const found = try cursor.seek(wanted);
                    seen.getPtr(found).?.* += 1;
                    try actual.writer.print("{d}|", .{wanted});
                    switch (found) {
                        .none => try actual.writer.writeAll("none\n"),
                        // The 1 or 0 at the end tells whether the match was exact, and is compared with `=` in SQL.
                        .exact => try actual.writer.print("{d}|1\n", .{cursor.currentRowid()}),
                        .greater => try actual.writer.print("{d}|0\n", .{cursor.currentRowid()}),
                    }
                }
                try sql.writer.writeAll(
                    \\) SELECT r || '|' || ifnull(f || '|' || (f = r), 'none') FROM
                    \\ (SELECT i, r, (SELECT rowid FROM t WHERE rowid >= r ORDER BY rowid LIMIT 1) AS f FROM w) ORDER BY i;
                );
                try dump.compare(try dump.query(arena, space, sqlite3, database, sql.written(), &log.writer), actual.written(), &log.writer);
            }
            for (std.enums.values(azito.cursor.Found)) |found| try testing.expect(seen.get(found).? > 1000);
        }
    }.run);
}
