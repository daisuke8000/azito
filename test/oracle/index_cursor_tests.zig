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
const Bound = azito.index_cursor.Bound;
const IndexCursor = azito.index_cursor.IndexCursor;
const Opened = cursor_tests.Opened;
const OrderTerm = azito.index_cursor.Term;
const Value = azito.record.Value;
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

            try self.writeItem(&out.writer, &cursor, order, prefix);
        }
        return out.written();
    }

    /// Writes the current item as one line, in the same way as `readItems`.
    fn writeItem(self: Checker, out: *Io.Writer, cursor: *const IndexCursor, order: ?[]const usize, prefix: []const u8) !void {
        const content = try cursor.readContent(self.space.gpa);
        defer content.deinit(self.space.gpa);
        var values: std.ArrayList([]const u8) = .empty;
        var record: azito.record.Reader = try .init(content.bytes);
        while (try record.next()) |value| {
            var text: Io.Writer.Allocating = .init(self.arena);
            try cursor_tests.writeValue(&text.writer, value);
            try values.append(self.arena, text.written());
        }
        try out.writeAll(prefix);
        if (order) |positions| {
            try testing.expectEqual(positions.len, values.items.len);
            for (positions, 0..) |position, i| {
                if (i > 0) try out.writeByte('|');
                try out.writeAll(values.items[position]);
            }
        } else try out.writeAll(try std.mem.join(self.arena, "|", values.items));
        try out.writeByte('\n');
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

/// What the searches that were compared covered.
const Searched = struct {
    searches: usize = 0,
    /// Searches with at least one item that has the values, and with more than one.
    found: usize = 0,
    repeated: usize = 0,
    /// Searches with no item at the place or after it.
    past_end: usize = 0,
    /// Searches with more than one value.
    several_values: usize = 0,
    max_depth: usize = 0,
};

/// A tree to search, as sqlite3 describes it.
const Searchable = struct {
    table: []const u8,
    root: u32,
    /// The names of the values that decide the order, and how they are compared.
    names: []const []const u8,
    terms: []const OrderTerm,
    /// The condition of a partial index with its `WHERE`, or nothing.
    condition: []const u8,
};

/// Compares the places that `IndexCursor.seek` finds with the ones that sqlite3 counts.
const SearchChecker = struct {
    checker: Checker,
    random: std.Random,
    searched: *Searched,

    /// The trees of all indexes and `WITHOUT ROWID` tables.
    fn listTrees(self: SearchChecker) ![]const Searchable {
        const checker = self.checker;
        const arena = checker.arena;
        var trees: std.ArrayList(Searchable) = .empty;
        // The index that sqlite3 reports for the primary key of a `WITHOUT ROWID` table is the table itself, and only its key columns are in order.
        const Row = struct { []const u8, []const u8, u32, []const u8, u1 };
        for (try checker.queryRows(Row,
            \\SELECT json_array(name, tbl_name, rootpage, iif(instr(sql, ' WHERE ') > 0, substr(sql, instr(sql, ' WHERE ')), ''), 0)
            \\ FROM sqlite_schema WHERE type = 'index'
            \\UNION ALL SELECT json_array(l.name, s.name, s.rootpage, '', 1)
            \\ FROM sqlite_schema AS s JOIN pragma_table_list AS t ON t.name = s.name, pragma_index_list(s.name) AS l
            \\ WHERE s.type = 'table' AND t.schema = 'main' AND t.wr AND l.origin = 'pk';
        )) |row| {
            const index, const table, const root, const condition, const only_keys = row;
            const Column = struct { []const u8, []const u8, u1 };
            const columns = try checker.queryRows(Column, try std.fmt.allocPrint(arena,
                \\SELECT json_array(iif(cid = -1, 'rowid', name), coll, "desc") FROM pragma_index_xinfo('{s}') WHERE "key" OR NOT {d} ORDER BY seqno;
            , .{ try escape(arena, index), only_keys }));
            const names = try arena.alloc([]const u8, columns.len);
            const terms = try arena.alloc(OrderTerm, columns.len);
            for (columns, names, terms) |column, *name, *term| {
                name.* = column[0];
                term.* = .{ .collation = try .parse(column[1]), .is_descending = column[2] == 1 };
            }
            // In a UTF-16 file, only `BINARY` can be searched.
            const count = if (self.isUtf8()) terms.len else for (terms, 0..) |term, i| {
                if (term.collation != .binary) break i;
            } else terms.len;
            if (count == 0) continue;
            try trees.append(arena, .{ .table = table, .root = root, .names = names[0..count], .terms = terms[0..count], .condition = condition });
        }
        return trees.items;
    }

    fn isUtf8(self: SearchChecker) bool {
        return self.checker.opened.header.text_encoding == .utf8;
    }

    /// Searches every tree for values that are like those of its items.
    fn checkAll(self: SearchChecker) !void {
        for (try self.listTrees()) |tree| {
            errdefer std.debug.print("tree of {s} at page {d}\n", .{ tree.table, tree.root });
            var wanted: std.ArrayList([]const Value) = .empty;
            const items = try self.readValues(tree.root);
            if (items.len == 0) try wanted.append(self.checker.arena, &.{.{ .integer = 1 }});
            for (0..@min(40, 4 * items.len)) |i| {
                const item = switch (i) {
                    0 => items[0],
                    1 => items[items.len - 1],
                    else => items[self.random.uintLessThan(usize, items.len)],
                };
                // Most often one value, because longer ones are rarely in more than one item.
                const count = if (self.random.boolean()) 1 else self.random.intRangeAtMost(usize, 1, tree.terms.len);
                const values = try self.checker.arena.dupe(Value, item[0..count]);
                values[count - 1] = try self.vary(values[count - 1]);
                try wanted.append(self.checker.arena, values);
            }
            try self.check(tree, wanted.items);
        }
    }

    /// The values of every item in the tree.
    fn readValues(self: SearchChecker, root: u32) ![]const []const Value {
        const checker = self.checker;
        var cursor: IndexCursor = .init(&checker.opened.pager, checker.opened.header.usableSize(), root);
        defer cursor.deinit();
        var items: std.ArrayList([]const Value) = .empty;
        var found = try cursor.first();
        while (found) : (found = try cursor.next()) {
            const content = try cursor.readContent(checker.space.gpa);
            defer content.deinit(checker.space.gpa);
            var record: azito.record.Reader = try .init(try checker.arena.dupe(u8, content.bytes));
            var values: std.ArrayList(Value) = .empty;
            while (try record.next()) |value| try values.append(checker.arena, value);
            try items.append(checker.arena, values.items);
        }
        return items.items;
    }

    /// Returns `value` or one that is close to it in some order.
    fn vary(self: SearchChecker, value: Value) !Value {
        const choice = self.random.uintLessThan(u8, 8);
        if (choice < 2) return value;
        if (choice == 2) return .null;
        switch (value) {
            .null => return if (choice < 5) .{ .integer = 0 } else .{ .blob = "" },
            .integer => |integer| return switch (choice) {
                3, 4 => .{ .integer = integer -| 1 },
                5, 6 => .{ .integer = integer +| 1 },
                else => .{ .real = @floatFromInt(integer) },
            },
            .real => |real| return .{ .real = if (choice < 6) std.math.nextAfter(f64, real, std.math.inf(f64)) else -real },
            .text, .blob => |bytes| {
                // A UTF-16 text stays one that has whole units.
                const unit: usize = if (value == .text and !self.isUtf8()) 2 else 1;
                const copy = try self.checker.arena.alloc(u8, bytes.len + unit);
                @memcpy(copy[0..bytes.len], bytes);
                @memset(copy[bytes.len..], ' ');
                const changed: []const u8 = switch (choice) {
                    3 => copy,
                    4 => copy[0..bytes.len -| unit],
                    5 => changed: {
                        if (bytes.len > 0) copy[bytes.len - 1] ^= 1;
                        break :changed copy[0..bytes.len];
                    },
                    6 => changed: {
                        for (copy) |*byte| byte.* = if (std.ascii.isLower(byte.*)) std.ascii.toUpper(byte.*) else std.ascii.toLower(byte.*);
                        break :changed copy[0..bytes.len];
                    },
                    else => return if (value == .text) .{ .blob = bytes } else .{ .text = if (self.isUtf8()) bytes else bytes[0 .. bytes.len & ~@as(usize, 1)] },
                };
                return if (value == .text) .{ .text = changed } else .{ .blob = changed };
            },
        }
    }

    /// Searches `tree` for each of `wanted`, and checks where the cursor is and what is next to it.
    fn check(self: SearchChecker, tree: Searchable, wanted: []const []const Value) !void {
        const checker = self.checker;
        const arena = checker.arena;
        var items: std.ArrayList([]const u8) = .empty;
        // `expectSameItems` compares this order with sqlite3.
        var lines = std.mem.tokenizeScalar(u8, try checker.readItems(tree.root, null, ""), '\n');
        while (lines.next()) |line| try items.append(arena, line);

        // With long values, the SQL can be longer than an argument may be, so pass it in a file.
        const sql_path = "search.sql";
        var sql: Io.Writer.Allocating = .init(arena);
        for (wanted) |values| try writeCountSql(arena, &sql.writer, tree, values);
        try checker.space.dir.writeFile(checker.space.io, .{ .sub_path = sql_path, .data = sql.written() });
        const result = try checker.sqlite3.run(checker.space, checker.database, &.{}, .{ .stdin = sql_path });
        defer result.deinit(checker.space.gpa);
        try testing.expectEqualStrings("", result.stderr);
        try testing.expect(result.term.success());

        var counts = std.mem.tokenizeScalar(u8, result.stdout, '\n');
        var cursor: IndexCursor = .init(&checker.opened.pager, checker.opened.header.usableSize(), tree.root);
        defer cursor.deinit();
        for (wanted) |values| {
            errdefer std.debug.print("search for {f}\n", .{std.json.fmt(values, .{})});
            var parts = std.mem.splitScalar(u8, counts.next().?, '|');
            const before = try std.fmt.parseInt(usize, parts.next().?, 10);
            const through = before + try std.fmt.parseInt(usize, parts.next().?, 10);
            for ([_]Bound{ .first, .after }, [_]usize{ before, through }) |bound, at| {
                errdefer std.debug.print("{t}: expected item {d} of {d}\n", .{ bound, at, items.items.len });
                const found = try cursor.seek(tree.terms, values, bound);
                try testing.expectEqual(at < items.items.len, found);
                if (!found) {
                    self.searched.past_end += 1;
                    // From the end, the way back starts at the last item.
                    try testing.expectEqual(items.items.len > 0, try cursor.last());
                    if (items.items.len > 0) try self.expectItem(items.items[at - 1], &cursor);
                    continue;
                }
                self.searched.max_depth = @max(self.searched.max_depth, cursor.path.depth);
                try self.expectItem(items.items[at], &cursor);
                if (try cursor.previous()) {
                    try self.expectItem(items.items[at - 1], &cursor);
                    try testing.expect(try cursor.next());
                    try self.expectItem(items.items[at], &cursor);
                } else {
                    try testing.expectEqual(0, at);
                    try testing.expect(try cursor.seek(tree.terms, values, bound));
                }
                try testing.expectEqual(at + 1 < items.items.len, try cursor.next());
                if (at + 1 < items.items.len) try self.expectItem(items.items[at + 1], &cursor);
            }
            self.searched.searches += 1;
            self.searched.found += @intFromBool(through > before);
            self.searched.repeated += @intFromBool(through > before + 1);
            self.searched.several_values += @intFromBool(values.len > 1);
        }
        try testing.expectEqual(null, counts.next());

        // The whole way back.
        var found = try cursor.last();
        var i = items.items.len;
        while (found) : (found = try cursor.previous()) {
            try testing.expect(i > 0);
            i -= 1;
            try self.expectItem(items.items[i], &cursor);
        }
        try testing.expectEqual(0, i);
    }

    fn expectItem(self: SearchChecker, expected: []const u8, cursor: *const IndexCursor) !void {
        var line: Io.Writer.Allocating = .init(self.checker.arena);
        try self.checker.writeItem(&line.writer, cursor, null, "");
        try testing.expectEqualStrings(expected, std.mem.trimEnd(u8, line.written(), "\n"));
    }

    /// Writes a query for how many rows come before the ones with `values`, and for how many have them.
    fn writeCountSql(arena: Allocator, writer: *Io.Writer, tree: Searchable, values: []const Value) !void {
        try writer.writeAll("WITH azito_wanted(");
        for (0..values.len) |i| try writer.print("{s}w{d}", .{ if (i > 0) ", " else "", i });
        try writer.writeAll(") AS (VALUES (");
        for (values, 0..) |value, i| {
            if (i > 0) try writer.writeAll(", ");
            try writeLiteral(writer, value);
        }
        // For a row, `before` is `a < w0 OR (a = w0 AND (b < w1 OR (b = w1 AND (0))))`.
        try writer.writeAll(")) SELECT coalesce(sum(");
        for (tree.names[0..values.len], tree.terms[0..values.len], 0..) |name, term, i| {
            const column = try quoteTerm(arena, name, term);
            // NULL is the smallest value.
            try writer.print("({0s} {1s} +w{2d} OR ({0s} IS {3s} NULL AND +w{2d} IS {4s} NULL) OR ({0s} IS +w{2d} AND (", .{
                column,
                if (term.is_descending) ">" else "<",
                i,
                if (term.is_descending) "NOT" else "",
                if (term.is_descending) "" else "NOT",
            });
        }
        try writer.writeByte('0');
        for (values) |_| try writer.writeAll(")))");
        try writer.writeAll("), 0), coalesce(sum(");
        for (tree.names[0..values.len], tree.terms[0..values.len], 0..) |name, term, i| {
            if (i > 0) try writer.writeAll(" AND ");
            try writer.print("{s} IS +w{d}", .{ try quoteTerm(arena, name, term), i });
        }
        try writer.print("), 0) FROM azito_wanted, {s} AS t NOT INDEXED{s};\n", .{ try dump.quoteName(arena, tree.table), tree.condition });
    }

    /// The `+` keeps sqlite3 from converting the values by the affinity of the column.
    fn quoteTerm(arena: Allocator, name: []const u8, term: OrderTerm) ![]const u8 {
        return std.fmt.allocPrint(arena, "+t.{s} COLLATE {t}", .{ try dump.quoteName(arena, name), term.collation });
    }

    fn writeLiteral(writer: *Io.Writer, value: Value) !void {
        switch (value) {
            .null => try writer.writeAll("NULL"),
            .integer => |integer| try writer.print("{d}", .{integer}),
            .real => |real| try writer.print("ieee754_from_blob(x'{X:0>16}')", .{@as(u64, @bitCast(real))}),
            .text => |bytes| try writer.print("CAST(x'{X}' AS TEXT)", .{bytes}),
            .blob => |bytes| try writer.print("x'{X}'", .{bytes}),
        }
    }
};

/// Searches the trees of `database`, and adds what it covered to `searched`. With `values`, searches each index for each of them as its first value.
/// Without, searches for values that are like those of the items.
fn expectSamePlaces(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, database: []const u8, seed: u64, values: ?[]const Value, searched: *Searched, log: *Io.Writer) !void {
    var opened: Opened = undefined;
    try opened.open(space, database);
    defer opened.deinit();
    var prng: std.Random.DefaultPrng = .init(seed);
    var seen: Seen = .{};
    const checker: SearchChecker = .{
        .checker = .{
            .arena = arena,
            .space = space,
            .sqlite3 = sqlite3,
            .database = database,
            .log = log,
            .opened = &opened,
            .seen = &seen,
        },
        .random = prng.random(),
        .searched = searched,
    };
    const given = values orelse return checker.checkAll();
    const wanted = try arena.alloc([]const Value, given.len);
    for (wanted, given) |*one, *value| one.* = value[0..1];
    for (try checker.listTrees()) |tree| try checker.check(tree, wanted);
}

fn runSql(space: Workspace, sqlite3: oracle.Sqlite3, database: []const u8, sql: []const u8) !void {
    const result = try sqlite3.run(space, database, &.{sql}, .{});
    defer result.deinit(space.gpa);
    try testing.expectEqualStrings("", result.stderr);
    try testing.expect(result.term.success());
}

test "index cursor: values of every type are found where sqlite3 has them" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}", .{log.written()});
            const database = "types.db";
            try runSql(space, sqlite3, database,
                \\CREATE TABLE t(id INTEGER PRIMARY KEY, n INT, s TEXT, c TEXT COLLATE NOCASE, r REAL, v);
                \\INSERT INTO t VALUES (1,5,'5','Ab',1.0,5), (2,NULL,NULL,NULL,NULL,NULL), (3,'abc','abc','AB',1.5,'5'),
                \\ (4,7,'05','b',9007199254740992.0,5.0), (5,5,'5.0','ab',2,x'35'), (6,x'35',x'35','B ',-0.0,'abc'),
                \\ (7,9007199254740993,'7','','1e400',9007199254740993), (8,-1.5,'Abc','a',NULL,9007199254740992.0);
                \\CREATE INDEX t_n ON t(n);
                \\CREATE INDEX t_s ON t(s);
                \\CREATE INDEX t_c ON t(c);
                \\CREATE INDEX t_v ON t(v);
                \\CREATE INDEX t_v_desc ON t(v DESC, n);
                \\CREATE INDEX t_c_rtrim ON t(c COLLATE RTRIM DESC);
                \\CREATE INDEX t_part ON t(v) WHERE n > 5;
                \\CREATE TABLE w(a, b TEXT, c, PRIMARY KEY (b COLLATE NOCASE DESC, a)) WITHOUT ROWID;
                \\INSERT INTO w SELECT id, ifnull(c, 'b'), v FROM t;
                \\CREATE TABLE e(a);
                \\CREATE INDEX e_a ON e(a);
            );
            var seen: Seen = .{};
            try expectSameItems(arena, space, sqlite3, database, &seen, &log.writer);
            // The tree has 1.0 as an integer, so the comparison above would take it for another value.
            try runSql(space, sqlite3, database, "CREATE INDEX t_r ON t(r);");
            const wanted = [_]Value{
                .null,                            .{ .integer = 5 },                    .{ .integer = 2 },
                .{ .integer = 0 },                .{ .integer = std.math.minInt(i64) }, .{ .integer = std.math.maxInt(i64) },
                .{ .integer = 9007199254740991 }, .{ .integer = 9007199254740992 },     .{ .integer = 9007199254740993 },
                .{ .integer = 9007199254740994 }, .{ .real = 9007199254740992 },        .{ .real = -0.0 },
                .{ .real = 1.5 },                 .{ .real = 5 },                       .{ .real = -1.5 },
                .{ .real = 0x1p63 },              .{ .real = std.math.inf(f64) },       .{ .real = -std.math.inf(f64) },
                .{ .text = "" },                  .{ .text = "5" },                     .{ .text = "05" },
                .{ .text = "ab" },                .{ .text = "AB" },                    .{ .text = "ab " },
                .{ .text = "b" },                 .{ .text = "B  " },                   .{ .text = "abc" },
                .{ .text = "zz" },                .{ .blob = "" },                      .{ .blob = "5" },
                .{ .blob = "\xff" },
            };
            var searched: Searched = .{};
            try expectSamePlaces(arena, space, sqlite3, database, 0, &wanted, &searched, &log.writer);
            try expectSamePlaces(arena, space, sqlite3, database, 0, null, &searched, &log.writer);
            try testing.expect(searched.searches > 10 * wanted.len);
            try testing.expect(searched.repeated > 10 and searched.past_end > 10 and searched.several_values > 10);
        }
    }.run);
}

test "index cursor: items of the fixtures and the fixed seeds are found where sqlite3 has them" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var searched: Searched = .{};
            {
                var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                for (try fixtures_tests.listFixtures(arena)) |fixture| {
                    var log: Io.Writer.Allocating = .init(arena);
                    errdefer std.debug.print("{s}: {s}\n", .{ fixture.name, log.written() });
                    try space.dir.writeFile(space.io, .{ .sub_path = "copy.db", .data = try fixture.read(arena, "db") });
                    try expectSamePlaces(arena, space, sqlite3, "copy.db", 0, null, &searched, &log.writer);
                }
            }
            for (0..seeds.count) |seed| {
                errdefer std.debug.print("seed {d}\n", .{seed});
                var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                var log: Io.Writer.Allocating = .init(arena);
                errdefer std.debug.print("{s}", .{log.written()});
                const made = try data_gen.create(arena, space, sqlite3, seed, &log.writer);
                try expectSamePlaces(arena, space, sqlite3, made.database, seed, null, &searched, &log.writer);
                try space.dir.deleteFile(space.io, made.database);
            }
            try testing.expect(searched.found > 1000 and searched.found < searched.searches);
            try testing.expect(searched.repeated > 20 and searched.several_values > 100 and searched.max_depth >= 3);
        }
    }.run);
}

test "index cursor: long values are compared on their overflow pages too" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}", .{log.written()});
            const database = "long.db";
            // The values differ only after hundreds of equal bytes, and one in four is repeated.
            try runSql(space, sqlite3, database,
                \\PRAGMA page_size = 512;
                \\CREATE TABLE t(a TEXT, b BLOB);
                \\WITH RECURSIVE n(i) AS (VALUES (0) UNION ALL SELECT i + 1 FROM n WHERE i < 299)
                \\ INSERT INTO t SELECT printf('%.*c%s%03d%.*c', 300 + i % 3 * 400, 'x', iif(i % 2, 'y', 'Y'), i * 7 % 225, i % 5 * 200, ' '),
                \\ CAST(printf('%.*c%03d', 1500, 'x', i * 7 % 225) AS BLOB) FROM n;
                \\CREATE INDEX t_binary ON t(a);
                \\CREATE INDEX t_nocase ON t(a COLLATE NOCASE DESC, b);
                \\CREATE INDEX t_rtrim ON t(a COLLATE RTRIM);
                \\CREATE INDEX t_blob ON t(b DESC, a);
            );
            var seen: Seen = .{};
            try expectSameItems(arena, space, sqlite3, database, &seen, &log.writer);
            var searched: Searched = .{};
            for (0..3) |seed| try expectSamePlaces(arena, space, sqlite3, database, seed, null, &searched, &log.writer);
            try testing.expect(searched.repeated > 20 and searched.several_values > 50 and searched.max_depth >= 3);
        }
    }.run);
}

test "index cursor: the last of many values is found after a header with overflow pages" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}", .{log.written()});
            const database = "wide.db";
            const column_count = 600;
            var sql: Io.Writer.Allocating = .init(arena);
            try sql.writer.writeAll("PRAGMA page_size = 512;\n");
            for ([_][]const u8{ "CREATE TABLE wide(", "CREATE INDEX wide_all ON wide(" }) |start| {
                try sql.writer.writeAll(start);
                for (0..column_count) |i| try sql.writer.print("{s}c{d}", .{ if (i > 0) ", " else "", i });
                try sql.writer.writeAll(");\n");
            }
            // Only the last column differs. The one before it is long, so its serial type takes more than one byte.
            try sql.writer.writeAll("WITH RECURSIVE n(i) AS (VALUES (0) UNION ALL SELECT i + 1 FROM n WHERE i < 39) INSERT INTO wide SELECT ");
            for (0..column_count - 2) |i| try sql.writer.print("{d}, ", .{i % 3});
            try sql.writer.writeAll("printf('%.*c', 700, 'x'), i / 2 FROM n;\n");
            try runSql(space, sqlite3, database, sql.written());

            var opened: Opened = undefined;
            try opened.open(space, database);
            defer opened.deinit();
            const root = try std.fmt.parseInt(u32, std.mem.trim(u8, try dump.query(arena, space, sqlite3, database, "SELECT rootpage FROM sqlite_schema WHERE name = 'wide_all';", &log.writer), "\r\n"), 10);
            var cursor: IndexCursor = .init(&opened.pager, opened.header.usableSize(), root);
            defer cursor.deinit();
            var values: [column_count]Value = undefined;
            for (&values, 0..) |*value, i| value.* = .{ .integer = @intCast(i % 3) };
            const long: [700]u8 = @splat('x');
            values[column_count - 2] = .{ .text = &long };
            for (0..20) |i| {
                values[column_count - 1] = .{ .integer = @intCast(i) };
                // Two rows have these values, and the rowids start at 1.
                try testing.expect(try cursor.seek(&@as([column_count]OrderTerm, @splat(.{})), &values, .first));
                try testing.expectEqual(@as(i64, @intCast(2 * i + 1)), (try lastValue(arena, &cursor)).integer);
                const found = try cursor.seek(&@as([column_count]OrderTerm, @splat(.{})), &values, .after);
                try testing.expectEqual(i < 19, found);
                if (found) try testing.expectEqual(@as(i64, @intCast(2 * i + 3)), (try lastValue(arena, &cursor)).integer);
            }
        }
    }.run);
}

/// The last value of the current item, which is the rowid in an index of a table with rowids.
fn lastValue(arena: Allocator, cursor: *const IndexCursor) !Value {
    const content = try cursor.readContent(arena);
    var record: azito.record.Reader = try .init(content.bytes);
    var found: ?Value = null;
    while (try record.next()) |value| found = value;
    return found.?;
}

test "index cursor: a search among 100,000 items reads one page for each level" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}", .{log.written()});
            const database = "many.db";
            try runSql(space, sqlite3, database,
                \\PRAGMA page_size = 1024;
                \\CREATE TABLE g(id INTEGER PRIMARY KEY, k INT, s TEXT);
                \\WITH RECURSIVE n(i) AS (VALUES (1) UNION ALL SELECT i + 1 FROM n WHERE i < 100000)
                \\ INSERT INTO g SELECT i, i % 100, printf('%08d', i * 7919 % 100000) FROM n;
                \\CREATE INDEX g_k ON g(k);
                \\CREATE INDEX g_s ON g(s DESC);
            );
            var opened: Opened = undefined;
            try opened.open(space, database);
            defer opened.deinit();
            const Root = struct { name: []const u8, root: u32, is_descending: bool };
            const pages_sql = "SELECT json_object('name', name, 'root', rootpage, 'is_descending', json(iif(name = 'g_s', 'true', 'false'))) FROM sqlite_schema WHERE type = 'index' ORDER BY name;";
            var roots = std.mem.tokenizeAny(u8, try dump.query(arena, space, sqlite3, database, pages_sql, &log.writer), "\r\n");
            while (roots.next()) |line| {
                const index = try std.json.parseFromSliceLeaky(Root, arena, line, .{});
                errdefer std.debug.print("index {s}\n", .{index.name});
                // The conditions, the place where their items start and the one where they end. An end that is null is that of the tree.
                const Case = struct { []const u8, Value, Bound, ?struct { Value, Bound } };
                const cases: []const Case = if (index.is_descending) &.{
                    .{ "s > '00099990'", .null, .first, .{ .{ .text = "00099990" }, .first } },
                    .{ "s = '00050000'", .{ .text = "00050000" }, .first, .{ .{ .text = "00050000" }, .after } },
                    .{ "s <= '00000020'", .{ .text = "00000020" }, .first, null },
                    .{ "s < '00000020'", .{ .text = "00000020" }, .after, null },
                    .{ "s = 'x'", .{ .text = "x" }, .first, .{ .{ .text = "x" }, .after } },
                } else &.{
                    .{ "k = 42", .{ .integer = 42 }, .first, .{ .{ .integer = 42 }, .after } },
                    .{ "k < 1", .null, .after, .{ .{ .integer = 1 }, .first } },
                    .{ "k > 97", .{ .integer = 97 }, .after, null },
                    .{ "k = 42.5", .{ .real = 42.5 }, .first, .{ .{ .real = 42.5 }, .after } },
                };
                const terms: []const OrderTerm = &.{.{ .is_descending = index.is_descending }};
                for (cases) |case| {
                    const condition, const start, const start_bound, const end = case;
                    errdefer std.debug.print("{s}\n", .{condition});
                    const sql = try std.fmt.allocPrint(arena, "SELECT id FROM g WHERE {s} ORDER BY {s}, id;", .{ condition, if (index.is_descending) "s DESC" else "k" });
                    const expected = try dump.query(arena, space, sqlite3, database, sql, &log.writer);

                    // `first` of NULL in a descending tree is its end, so start from the first item there.
                    const from_start = index.is_descending and start == .null;
                    var first: Place = try .find(space, &opened, index.root, if (from_start) null else .{ terms, start, start_bound });
                    defer first.deinit();
                    const end_rowid = if (end) |place| rowid: {
                        var after: Place = try .find(space, &opened, index.root, .{ terms, place[0], place[1] });
                        defer after.deinit();
                        break :rowid if (after.found) (try lastValue(arena, &after.cursor)).integer else null;
                    } else null;

                    var actual: Io.Writer.Allocating = .init(arena);
                    while (first.found) : (first.found = try first.cursor.next()) {
                        const rowid = (try lastValue(arena, &first.cursor)).integer;
                        if (rowid == end_rowid) break;
                        try actual.writer.print("{d}\n", .{rowid});
                    }
                    try dump.compare(expected, actual.written(), &log.writer);
                }
            }
        }

        /// A cursor that was moved once, with a cache of its own.
        const Place = struct {
            gpa: Allocator,
            pager: *azito.pager.Pager,
            counted: *azito.FaultStorage,
            file: azito.Storage,
            cursor: IndexCursor,
            found: bool,

            /// Moves to the first item if there is no `target`. Checks how many pages that reads.
            fn find(space: Workspace, opened: *Opened, root: u32, target: ?struct { []const OrderTerm, Value, Bound }) !Place {
                const gpa = space.gpa;
                const counted = try gpa.create(azito.FaultStorage);
                errdefer gpa.destroy(counted);
                counted.* = .init(gpa, .{ .n = std.math.maxInt(u64), .options = .{ .op = .read } });
                const file = try counted.wrap(try opened.files.openReadOnly());
                errdefer file.close();
                const pager = try gpa.create(azito.pager.Pager);
                errdefer gpa.destroy(pager);
                pager.* = .init(gpa, file, opened.header, azito.cursor.max_depth + 1);
                errdefer pager.deinit();
                var cursor: IndexCursor = .init(pager, opened.header.usableSize(), root);
                errdefer cursor.deinit();

                // All leaves are equally deep.
                var any: IndexCursor = .init(&opened.pager, opened.header.usableSize(), root);
                defer any.deinit();
                try testing.expect(try any.first());
                const depth = any.path.depth;
                try testing.expect(depth >= 3 and depth <= 4);

                const found = if (target) |place| try cursor.seek(place[0], &.{place[1]}, place[2]) else try cursor.first();
                try testing.expectEqual(depth, counted.count);
                return .{ .gpa = gpa, .pager = pager, .counted = counted, .file = file, .cursor = cursor, .found = found };
            }

            fn deinit(self: *Place) void {
                self.cursor.deinit();
                self.pager.deinit();
                self.gpa.destroy(self.pager);
                self.file.close();
                self.gpa.destroy(self.counted);
            }
        };
    }.run);
}
