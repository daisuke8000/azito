//! Tests that compare the indexes and `WITHOUT ROWID` tables that `azito.index_cursor` reads with the answers of the real sqlite3.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;
const azito = @import("azito");
const cursor_tests = @import("cursor_tests.zig");
const data_gen = @import("data_gen.zig");
const dump = @import("dump.zig");
const fixtures_tests = @import("fixtures_tests.zig");
const oracle = @import("sqlite3.zig");
const seeds = @import("seeds.zig");
const IndexCursor = azito.index_cursor.IndexCursor;
const Opened = cursor_tests.Opened;
const Workspace = @import("workspace.zig").Workspace;

/// Whether the trees that were compared had the shapes that are easy to read wrongly.
const Seen = struct {
    indexes: usize = 0,
    tables: usize = 0,
    items: usize = 0,
    max_depth: usize = 0,
    /// Entries on interior pages.
    interior_items: usize = 0,
    /// Entries on interior pages that overflow.
    interior_overflows: usize = 0,
};

/// Reads one database with both sqlite3 and `IndexCursor`.
const Checker = struct {
    arena: Allocator,
    space: Workspace,
    sqlite3: oracle.Sqlite3,
    database: []const u8,
    log: *Io.Writer,
    opened: *Opened,
    seen: *Seen,

    fn query(self: Checker, sql: []const u8) ![]const u8 {
        return dump.query(self.arena, self.space, self.sqlite3, self.database, sql, self.log);
    }

    /// Reads an answer in which every line is one JSON array. That keeps a row on one line even if a name contains a newline.
    fn queryRows(self: Checker, comptime Row: type, sql: []const u8) ![]const Row {
        var rows: std.ArrayList(Row) = .empty;
        var lines = std.mem.tokenizeAny(u8, try self.query(sql), "\r\n");
        while (lines.next()) |line| try rows.append(self.arena, try std.json.parseFromSliceLeaky(Row, self.arena, line, .{}));
        return rows.items;
    }

    /// Reads every entry of the tree at `root`. Writes one line per entry, with the values in the order of `order`, or as they are in the tree if it is null.
    /// Puts `prefix` at the start of every line.
    fn readItems(self: Checker, root: u32, order: ?[]const usize, prefix: []const u8) ![]const u8 {
        var cursor: IndexCursor = .init(&self.opened.pager, self.opened.header.usableSize(), root);
        defer cursor.deinit();
        var out: Io.Writer.Allocating = .init(self.arena);
        var found = try cursor.first();
        while (found) : (found = try cursor.next()) {
            const level = cursor.path.top();
            self.seen.items += 1;
            self.seen.max_depth = @max(self.seen.max_depth, cursor.path.depth);
            switch (try level.tree.cell(level.index)) {
                .index_interior => |cell| {
                    self.seen.interior_items += 1;
                    if (cell.payload.overflow_page != null) self.seen.interior_overflows += 1;
                },
                else => {},
            }

            const content = try cursor.readContent(self.space.gpa);
            defer content.deinit(self.space.gpa);
            var values: std.ArrayList([]const u8) = .empty;
            var record: azito.record.Reader = try .init(content.bytes);
            while (try record.next()) |value| {
                var text: Io.Writer.Allocating = .init(self.arena);
                try cursor_tests.writeValue(&text.writer, value);
                try values.append(self.arena, text.written());
            }
            try out.writer.writeAll(prefix);
            if (order) |positions| {
                try testing.expectEqual(positions.len, values.items.len);
                for (positions, 0..) |position, i| {
                    if (i > 0) try out.writer.writeByte('|');
                    try out.writer.writeAll(values.items[position]);
                }
            } else try out.writer.writeAll(try std.mem.join(self.arena, "|", values.items));
            try out.writer.writeByte('\n');
        }
        return out.written();
    }

    /// Compares every entry of an index with what sqlite3 returns when it uses that index, in the order of that index.
    fn checkIndex(self: Checker, name: []const u8, table: []const u8, root: u32) !void {
        errdefer std.debug.print("index {s}\n", .{name});
        // At the end come the rowid or the primary key columns that are not there yet. A column that is an expression has no name, so this cannot handle it.
        const Term = struct { ?[]const u8, []const u8, u1 };
        const terms = try self.queryRows(Term, try std.fmt.allocPrint(self.arena,
            \\SELECT json_array(iif(cid = -1, 'rowid', name), coll, "desc") FROM pragma_index_xinfo('{s}') ORDER BY seqno;
        , .{try escape(self.arena, name)}));
        try testing.expect(terms.len > 0);
        var sql: Io.Writer.Allocating = .init(self.arena);
        try sql.writer.writeAll("SELECT ");
        for (terms, 0..) |term, i| {
            if (i > 0) try sql.writer.writeAll(", ");
            try dump.writeValueSql(&sql.writer, try dump.quoteName(self.arena, term[0] orelse return error.ExpressionIndex));
        }
        // If the index cannot be used, sqlite3 gives an error.
        try sql.writer.print(" FROM {s} INDEXED BY {s}", .{ try dump.quoteName(self.arena, table), try dump.quoteName(self.arena, name) });
        // A partial index can be used only with the same condition.
        const condition = "SELECT json_array(substr(sql, instr(sql, ' WHERE '))) FROM sqlite_schema WHERE name = '{s}' AND instr(sql, ' WHERE ') > 0;";
        for (try self.queryRows(struct { []const u8 }, try std.fmt.allocPrint(self.arena, condition, .{try escape(self.arena, name)}))) |row| {
            try sql.writer.writeAll(row[0]);
        }
        for (terms, 0..) |term, i| {
            try sql.writer.print("{s}{s} COLLATE {s}{s}", .{
                if (i == 0) " ORDER BY " else ", ",
                try dump.quoteName(self.arena, term[0].?),
                try dump.quoteName(self.arena, term[1]),
                if (term[2] == 1) " DESC" else "",
            });
        }
        try sql.writer.writeByte(';');
        try dump.compare(try self.query(sql.written()), try self.readItems(root, null, ""), self.log);
    }

    /// Compares every row of a `WITHOUT ROWID` table with what sqlite3 returns in primary key order.
    fn checkTable(self: Checker, name: []const u8, root: u32) !void {
        errdefer std.debug.print("table {s}\n", .{name});
        // In the tree, the primary key columns come first. `dumpTable` has the columns in the order they were declared.
        const positions = try self.queryRows(struct { usize }, try std.fmt.allocPrint(self.arena,
            \\SELECT json_array(x.seqno) FROM pragma_index_list('{s}') AS l, pragma_index_xinfo(l.name) AS x
            \\ WHERE l.origin = 'pk' ORDER BY x.cid;
        , .{try escape(self.arena, name)}));
        const order = try self.arena.alloc(usize, positions.len);
        for (order, positions) |*position, row| position.* = row[0];
        const expected = try dump.dumpTable(self.arena, self.space, self.sqlite3, self.database, name, self.log);
        // The line starts with an empty rowid.
        try dump.compare(expected, try self.readItems(root, order, "|"), self.log);
    }

    /// Compares every index and every `WITHOUT ROWID` table.
    fn checkAll(self: Checker) !void {
        const Index = struct { []const u8, []const u8, u32 };
        for (try self.queryRows(Index, "SELECT json_array(name, tbl_name, rootpage) FROM sqlite_schema WHERE type = 'index' ORDER BY name;")) |index| {
            try self.checkIndex(index[0], index[1], index[2]);
            self.seen.indexes += 1;
        }
        const Table = struct { []const u8, u32 };
        for (try self.queryRows(Table,
            \\SELECT json_array(s.name, s.rootpage) FROM sqlite_schema AS s JOIN pragma_table_list AS t ON t.name = s.name
            \\ WHERE s.type = 'table' AND t.schema = 'main' AND t.wr ORDER BY s.name;
        )) |table| {
            try self.checkTable(table[0], table[1]);
            self.seen.tables += 1;
        }
    }
};

fn escape(arena: Allocator, name: []const u8) ![]const u8 {
    return std.mem.replaceOwned(u8, arena, name, "'", "''");
}

/// Compares every index and `WITHOUT ROWID` table of `database`, and adds what it saw to `seen`.
fn expectSameItems(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, database: []const u8, seen: *Seen, log: *Io.Writer) !void {
    var opened: Opened = undefined;
    try opened.open(space, database);
    defer opened.deinit();
    const checker: Checker = .{
        .arena = arena,
        .space = space,
        .sqlite3 = sqlite3,
        .database = database,
        .log = log,
        .opened = &opened,
        .seen = seen,
    };
    try checker.checkAll();
}

test "index cursor: every index and WITHOUT ROWID table of the fixtures is read like sqlite3" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var seen: Seen = .{};
            for (try fixtures_tests.listFixtures(arena)) |fixture| {
                var log: Io.Writer.Allocating = .init(arena);
                errdefer std.debug.print("{s}: {s}\n", .{ fixture.name, log.written() });
                try space.dir.writeFile(space.io, .{ .sub_path = "copy.db", .data = try fixture.read(arena, "db") });
                try expectSameItems(arena, space, sqlite3, "copy.db", &seen, &log.writer);
            }
            try testing.expect(seen.indexes > 0 and seen.tables > 0 and seen.interior_items > 0);
        }
    }.run);
}

test "index cursor: every index and WITHOUT ROWID table of the fixed seeds is read like sqlite3" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            for (0..seeds.count) |seed| {
                errdefer std.debug.print("seed {d}\n", .{seed});
                var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                var log: Io.Writer.Allocating = .init(arena);
                errdefer std.debug.print("{s}", .{log.written()});

                const made = try data_gen.create(arena, space, sqlite3, seed, &log.writer);
                var seen: Seen = .{};
                try expectSameItems(arena, space, sqlite3, made.database, &seen, &log.writer);
                // Every seed has a deep index and a `WITHOUT ROWID` table with an index.
                try testing.expect(seen.indexes >= 2 and seen.tables >= 1);
                try testing.expect(seen.max_depth >= 3 and seen.interior_items > 0);
                try space.dir.deleteFile(space.io, made.database);
            }
        }
    }.run);
}

test "index cursor: deep trees with overflowing interior items are read like sqlite3" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}", .{log.written()});
            const database = "deep.db";
            // Half of the values overflow. The first 8 characters decide the sort order, so the rows are not inserted in that order.
            const result = try sqlite3.run(space, database, &.{
                \\PRAGMA page_size = 512;
                \\CREATE TABLE t(a TEXT, b);
                \\CREATE TABLE w(b, a TEXT, PRIMARY KEY (a DESC, b)) WITHOUT ROWID;
                \\WITH RECURSIVE n(i) AS (VALUES (0) UNION ALL SELECT i + 1 FROM n WHERE i < 1999)
                \\ INSERT INTO t SELECT printf('%08d%.*c', i * 7919 % 2000, 1 + i % 2 * (100 + i % 1200), 'x'), i FROM n;
                \\INSERT INTO w SELECT b, a FROM t;
                \\CREATE INDEX t_a ON t(a, b DESC);
                \\CREATE INDEX w_b ON w(b);
                \\DELETE FROM t WHERE b % 3 = 1;
                \\DELETE FROM w WHERE b % 3 = 1;
            }, .{});
            defer result.deinit(space.gpa);
            try testing.expectEqualStrings("", result.stderr);
            try testing.expect(result.term.success());
            var seen: Seen = .{};
            try expectSameItems(arena, space, sqlite3, database, &seen, &log.writer);
            try testing.expectEqual(2, seen.indexes);
            try testing.expectEqual(1, seen.tables);
            // 667 of the 2000 rows were deleted, and the rest are in each of the three trees.
            try testing.expectEqual(3 * 1333, seen.items);
            try testing.expect(seen.max_depth >= 4);
            try testing.expect(seen.interior_overflows > 10);
        }
    }.run);
}
