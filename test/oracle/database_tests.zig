//! Tests that compare the rows that `azito.Database` reads with `SELECT *` in the real sqlite3.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;
const azito = @import("azito");
const data_gen = @import("data_gen.zig");
const dump = @import("dump.zig");
const fixtures_tests = @import("fixtures_tests.zig");
const LowerParts = @import("cursor_tests.zig").Opened;
const oracle = @import("sqlite3.zig");
const schema_tests = @import("schema_tests.zig");
const seeds = @import("seeds.zig");
const Database = azito.Database;
const Value = azito.database.Value;
const Workspace = @import("workspace.zig").Workspace;

const encodings = [_][]const u8{ "UTF-8", "UTF-16le", "UTF-16be" };

/// A database opened for reading only.
pub const Opened = struct {
    clock: azito.ManualClock,
    prng: std.Random.DefaultPrng,
    /// The open file points to this, so keep it until the file is closed.
    files: azito.OsStorage,
    file: azito.Storage,
    db: *Database,

    pub fn init(self: *Opened, space: Workspace, name: []const u8) !void {
        self.clock = .{};
        self.prng = .init(0);
        self.files = .init(space.gpa, space.io, space.dir, name, self.clock.clock(), self.prng.random());
        self.file = try self.files.openReadOnly();
        errdefer self.file.close();
        self.db = try .open(space.gpa, self.file, .{});
    }

    pub fn deinit(self: *Opened) void {
        self.db.close();
        self.file.close();
    }
};

/// What one test uses. `run` makes a new one for each sqlite3.
const Context = struct {
    arena: Allocator,
    space: Workspace,
    sqlite3: oracle.Sqlite3,
    log: *Io.Writer,
    /// Maps a column name to the text of the real number written in its `DEFAULT`. Used only to compare with versions of sqlite3 before 3.55.
    written_reals: std.StringHashMapUnmanaged([]const u8) = .empty,

    /// If the test fails, prints what was written to `log`.
    fn run(comptime function: fn (Context) anyerror!void) !void {
        try oracle.forEach(struct {
            fn call(space: Workspace, sqlite3: oracle.Sqlite3) !void {
                var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
                defer arena_state.deinit();
                var log: Io.Writer.Allocating = .init(arena_state.allocator());
                errdefer std.debug.print("{s}\n", .{log.written()});
                try function(.{ .arena = arena_state.allocator(), .space = space, .sqlite3 = sqlite3, .log = &log.writer });
            }
        }.call);
    }

    fn create(self: Context, database: []const u8, sql: []const u8) !void {
        return schema_tests.create(self.arena, self.space, self.sqlite3, database, sql, self.log);
    }

    fn query(self: Context, database: []const u8, sql: []const u8) ![]const u8 {
        return schema_tests.runScript(self.arena, self.space, self.sqlite3, database, sql, self.log);
    }

    /// Compares the names of all tables and all their rows in `SELECT *`. Fails if there is even one unsupported table. Returns how many rows were compared.
    fn expectSameTables(self: Context, database: []const u8) !usize {
        var opened: Opened = undefined;
        try opened.init(self.space, database);
        defer opened.deinit();
        return self.expectSameOpened(opened.db, database);
    }

    /// Like `expectSameTables`, but reads with `db`, which is already open.
    fn expectSameOpened(self: Context, db: *Database, database: []const u8) !usize {
        const is_old = !try self.isAtLeast(3, 55);
        var script: Io.Writer.Allocating = .init(self.arena);
        var actual: Io.Writer.Allocating = .init(self.arena);
        var count: usize = 0;
        try script.writer.writeAll("SELECT 'table ' || name FROM sqlite_schema WHERE type = 'table' ORDER BY rowid;\n");
        for (try db.entries()) |entry| {
            if (entry.object == .table) try actual.writer.print("table {s}\n", .{entry.name});
        }
        for (try db.entries()) |entry| {
            if (entry.object != .table) continue;
            errdefer self.log.print("table: {s}\n", .{entry.name}) catch {}; // Do not hide the original error.
            const table = try db.table(entry.name);
            try self.writeSelect(&script.writer, database, table, is_old);
            count += try self.writeRows(&actual.writer, table, is_old);
        }
        try dump.compare(try self.query(database, script.written()), actual.written(), self.log);
        return count;
    }

    /// Compares every value in the list of tables, indexes and so on of the open `db`. Use this only for files whose text is UTF-8.
    fn expectSameEntries(self: Context, db: *Database, database: []const u8) !void {
        var actual: Io.Writer.Allocating = .init(self.arena);
        for (try db.entries()) |entry| {
            try actual.writer.print("{t}|{s}|{s}|{d}|{s}\n", .{ entry.object, entry.name, entry.table_name, entry.root_page, entry.sql orelse "null" });
        }
        const expected = try self.query(database, "SELECT type, name, tbl_name, rootpage, ifnull(sql, 'null') FROM sqlite_schema ORDER BY rowid;");
        try dump.compare(expected, actual.written(), self.log);
    }

    fn isAtLeast(self: Context, major: u32, minor: u32) !bool {
        try self.space.dir.writeFile(self.space.io, .{ .sub_path = "version.db", .data = "" });
        const output = try self.query("version.db", "SELECT sqlite_version();");
        return oracle.atLeastVersion(std.mem.trim(u8, output, "\r\n"), major, minor);
    }

    /// This takes the columns of `SELECT *` by position, so the answer differs if their order or number differs.
    /// Rows are sorted in the order of the table tree. Even with `NOT INDEXED`, 3.54 reads a `WITHOUT ROWID` table in the order of an index.
    fn writeSelect(self: Context, writer: *Io.Writer, database: []const u8, table: azito.database.Table, is_old: bool) !void {
        const arena = self.arena;
        try writer.writeAll("WITH w(r");
        for (0..table.columns().len) |i| try writer.print(", c{d}", .{i});
        try writer.print(") AS (SELECT {s}, * FROM {s} NOT INDEXED) SELECT r", .{
            if (table.definition.without_rowid) "''" else "rowid",
            try dump.quoteName(arena, table.name()),
        });
        for (table.columns(), 0..) |column, i| {
            try writer.writeAll(", ");
            const hides_zero = is_old and self.written_reals.contains(column.name);
            // Matches `answerOfOld`.
            if (hides_zero) try writer.print("CASE WHEN typeof(c{0d}) IN ('integer', 'real') AND c{0d} = 0 THEN 'integer:0' ELSE ", .{i});
            try dump.writeValueSql(writer, try std.fmt.allocPrint(arena, "c{d}", .{i}));
            if (hides_zero) try writer.writeAll(" END");
        }
        try writer.writeAll(" FROM w ORDER BY ");
        if (!table.definition.without_rowid) return writer.writeAll("r;\n");
        const key = try dump.primaryKey(arena, self.space, self.sqlite3, database, table.name(), self.log);
        try testing.expect(key.len > 0);
        for (key, 0..) |term, i| {
            if (i > 0) try writer.writeAll(", ");
            const index = for (table.columns(), 0..) |column, j| {
                if (std.mem.eql(u8, column.name, term.name)) break j;
            } else return error.NoSuchColumn;
            try term.writeOrder(arena, writer, try std.fmt.allocPrint(arena, "c{d}", .{index}));
        }
        try writer.writeAll(";\n");
    }

    /// Writes every row, reading forward. For a table with a rowid, also checks that reading backward gives the same rows.
    /// If `is_old`, writes the values that sqlite3 before 3.55 should return.
    fn writeRows(self: Context, writer: *Io.Writer, table: azito.database.Table, is_old: bool) !usize {
        var cursor = try table.cursor();
        defer cursor.deinit();
        var rows: std.ArrayList([]const u8) = .empty;
        var found = try cursor.first();
        while (found) : (found = try cursor.next()) {
            try rows.append(self.arena, try formatRow(self.arena, try cursor.readRow(), cursor.rowid()));
            if (!is_old) {
                try writer.writeAll(rows.items[rows.items.len - 1]);
                continue;
            }
            const values = try self.arena.dupe(Value, try cursor.readRow());
            for (values, 0..) |*value, i| value.* = try self.answerOfOld(&cursor, i, value.*);
            try writer.writeAll(try formatRow(self.arena, values, cursor.rowid()));
        }
        if (table.definition.without_rowid) return rows.items.len;
        var left = rows.items.len;
        found = try cursor.last();
        while (found) : (found = try cursor.previous()) {
            left -= 1;
            try testing.expectEqualStrings(rows.items[left], try formatRow(self.arena, try cursor.readRow(), cursor.rowid()));
        }
        try testing.expectEqual(0, left);
        return rows.items.len;
    }

    /// What sqlite3 before 3.55 should return for column `index` of the current row, where 3.55 returns `value`.
    /// They differ only in real defaults, in tables that got columns later.
    /// - In a TEXT column, the old versions return the text as it was written, without converting it to a number.
    ///   Here this checks only that `value` is the same number. The tests in `src/real_text.zig` check the text.
    /// - In other columns, the sign and the type of 0 depend on the version. All of them are compared as the integer 0.
    ///   The tests in `src/default_value.zig` check the sign.
    fn answerOfOld(self: Context, cursor: *azito.database.Cursor, index: usize, value: Value) !Value {
        const definition = cursor.table.definition;
        const written = self.written_reals.get(definition.columns[index].name) orelse return value;
        switch (value) {
            .real => |real| return if (real == 0) .{ .integer = 0 } else value,
            .null, .integer, .blob => return value,
            .text => {},
        }
        if (definition.columns[index].affinity != .text) return value;
        const content = switch (cursor.tree) {
            inline else => |*tree| try tree.readContent(self.arena),
        };
        var reader: azito.record.Reader = try .init(content.bytes);
        while (try reader.next()) |_| {}
        // Every version returns a value that is stored in the row unchanged.
        if (std.mem.findScalar(usize, definition.record_columns, index).? < reader.count) return value;

        const text = try value.text.toUtf8(self.arena);
        errdefer self.log.print("{s} was read as {s}\n", .{ written, text }) catch {}; // Do not hide the original error.
        // Text of 17 digits can be off by one unit in the last place.
        try testing.expect(std.math.approxEqRel(f64, try std.fmt.parseFloat(f64, written), try std.fmt.parseFloat(f64, text), 1e-15));
        return .{ .text = .{ .encoding = value.text.encoding, .bytes = switch (value.text.encoding) {
            .utf8 => written,
            .utf16le => try azito.text.utf8ToUtf16(self.arena, written, .little),
            .utf16be => try azito.text.utf8ToUtf16(self.arena, written, .big),
        } } };
    }

    /// The values of the first row of `table`, just as they are stored.
    fn firstStoredRow(self: Context, database: []const u8, table: []const u8) ![]const azito.record.Value {
        var lower: LowerParts = undefined;
        try lower.open(self.space, database);
        defer lower.deinit();
        const schema = try azito.schema.read(self.arena, &lower.pager, lower.header);
        const root = for (schema.entries) |entry| {
            if (std.mem.eql(u8, entry.name, table)) break entry.root_page;
        } else return error.NoSuchTable;
        var cursor: azito.cursor.Cursor = .init(&lower.pager, lower.header.usableSize(), root);
        defer cursor.deinit();
        try testing.expect(try cursor.first());
        const content = try cursor.readContent(self.arena);
        var reader: azito.record.Reader = try .init(try self.arena.dupe(u8, content.bytes));
        var values: std.ArrayList(azito.record.Value) = .empty;
        while (try reader.next()) |value| try values.append(self.arena, value);
        return values.items;
    }
};

/// Writes one line in the same form as `dump.zig`.
fn formatRow(arena: Allocator, values: []const Value, rowid: ?i64) ![]const u8 {
    var line: Io.Writer.Allocating = .init(arena);
    if (rowid) |number| try line.writer.print("{d}", .{number});
    for (values) |value| {
        try line.writer.writeByte('|');
        switch (value) {
            .null => try line.writer.writeAll("null"),
            .integer => |integer| try line.writer.print("integer:{d}", .{integer}),
            .real => |real| try line.writer.print("real:{X:0>16}", .{@as(u64, @bitCast(real))}),
            .text => |text| try line.writer.print("text:{X}", .{text.bytes}),
            .blob => |bytes| try line.writer.print("blob:{X}", .{bytes}),
        }
    }
    try line.writer.writeByte('\n');
    return line.written();
}

test "database: every table of the fixtures is read like SELECT *" {
    try Context.run(struct {
        fn run(context: Context) !void {
            for (try fixtures_tests.listFixtures(context.arena)) |fixture| {
                errdefer std.debug.print("{s}\n", .{fixture.name});
                try context.space.dir.writeFile(context.space.io, .{ .sub_path = "copy.db", .data = try fixture.read(context.arena, "db") });
                try testing.expect(try context.expectSameTables("copy.db") > 0);
            }
        }
    }.run);
}

test "database: every table of the fixed seeds is read like SELECT *" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            for (0..seeds.count) |seed| {
                errdefer std.debug.print("seed {d}\n", .{seed});
                var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                var log: Io.Writer.Allocating = .init(arena);
                errdefer std.debug.print("{s}\n", .{log.written()});
                const context: Context = .{ .arena = arena, .space = space, .sqlite3 = sqlite3, .log = &log.writer };
                const made = try data_gen.create(arena, space, sqlite3, seed, &log.writer);
                try testing.expect(try context.expectSameTables(made.database) > 100);
                try space.dir.deleteFile(space.io, made.database);
            }
        }
    }.run);
}

/// Defaults for the added columns.
const added_defaults = [_][]const u8{
    "NULL",    "0",     "-7",      "1.5",   "-0.25",              "9223372036854775807",   "9223372036854775808", "0x10", "TRUE",
    "'5'",     "' 5 '", "'-0.50'", "'1e3'", "'9007199254740993'", "'9223372036854775808'", "'1.5x'",              "''",
    "'既定 😀'",
    "x'31ff'",
};

/// Real defaults for the added columns whose text in a TEXT column can differ from what was written.
const added_reals = [_][]const u8{
    "1.50", "1.0", "-0.0", "0.0001", "1e-5", "0.000999", "3.14159265358979", "0.30000000000000004", "1e16", "-1e17", "-0.1499e42", "1e999",
};

test "database: a table with columns added later gives old rows the defaults" {
    try Context.run(struct {
        fn run(context: Context) !void {
            var with_reals = context;
            for (added_reals, added_defaults.len..) |default, j| {
                try with_reals.written_reals.put(context.arena, try std.fmt.allocPrint(context.arena, "a{d}", .{j}), default);
            }
            for (encodings) |encoding| {
                errdefer std.debug.print("{s}\n", .{encoding});
                var sql: Io.Writer.Allocating = .init(context.arena);
                try sql.writer.print("PRAGMA encoding = '{s}';\n", .{encoding});
                for ([_][]const u8{ "", "INTEGER", "TEXT", "BLOB", "REAL", "NUMERIC" }, 0..) |declared_type, i| {
                    try sql.writer.print("CREATE TABLE t{d}(v);\nINSERT INTO t{d} VALUES ('old');\n", .{ i, i });
                    for (added_defaults ++ added_reals, 0..) |default, j| {
                        try sql.writer.print("ALTER TABLE t{d} ADD COLUMN a{d} {s} DEFAULT {s};\n", .{ i, j, declared_type, default });
                        // Also make rows that have only some of the columns.
                        if (j % 5 == 0) try sql.writer.print("INSERT INTO t{d} DEFAULT VALUES;\n", .{i});
                    }
                    try sql.writer.print("ALTER TABLE t{d} ADD COLUMN bare {s};\n", .{ i, declared_type });
                }
                try sql.writer.writeAll(
                    \\CREATE TABLE keyed(v, k PRIMARY KEY) WITHOUT ROWID;
                    \\INSERT INTO keyed VALUES ('old', 1);
                    \\ALTER TABLE keyed ADD COLUMN r REAL DEFAULT 2;
                    \\ALTER TABLE keyed ADD COLUMN s TEXT DEFAULT 'é';
                    \\INSERT INTO keyed VALUES ('new', 0, 3, 'x');
                    \\
                );
                try context.create("added.db", sql.written());
                try testing.expectEqual(1, (try context.firstStoredRow("added.db", "t0")).len);
                try testing.expectEqual(6 * 8 + 2, try with_reals.expectSameTables("added.db"));
            }
        }
    }.run);
}

test "database: random real defaults have the value and the text of sqlite3" {
    try Context.run(struct {
        const table_count = 20;
        const column_count = 100;

        fn run(context: Context) !void {
            var prng: std.Random.DefaultPrng = .init(35);
            const random = prng.random();
            var with_reals = context;
            var sql: Io.Writer.Allocating = .init(context.arena);
            const writer = &sql.writer;
            try writer.writeAll("BEGIN;\n");
            for (0..table_count) |i| {
                try writer.print("CREATE TABLE t{d}(v);\nINSERT INTO t{d} VALUES (1);\n", .{ i, i });
                for (0..column_count) |j| {
                    // Look at both the value and the text.
                    const name = try std.fmt.allocPrint(context.arena, "c{d}_{d}", .{ i, j });
                    var default: Io.Writer.Allocating = .init(context.arena);
                    if (random.boolean()) try default.writer.writeByte('-');
                    // Numbers that start with 9 often go wrong in the last digit.
                    try default.writer.print("{d}.", .{if (random.boolean()) 9 else random.uintLessThan(u8, 10)});
                    for (0..random.uintAtMost(usize, 24)) |_| try default.writer.print("{d}", .{random.uintLessThan(u8, 10)});
                    const exponent = if (random.boolean()) random.intRangeAtMost(i32, -8, 20) else random.intRangeAtMost(i32, -325, 308);
                    try default.writer.print("e{d}", .{exponent});
                    try writer.print("ALTER TABLE t{d} ADD COLUMN {s} {s} DEFAULT {s};\n", .{ i, name, if (j % 4 == 0) "REAL" else "TEXT", default.written() });
                    try with_reals.written_reals.put(context.arena, name, default.written());
                }
            }
            try writer.writeAll("COMMIT;\n");
            try context.create("reals.db", sql.written());
            try testing.expectEqual(table_count, try with_reals.expectSameTables("reals.db"));
        }
    }.run);
}

test "database: only old rows without a value for an expression default are unsupported" {
    try Context.run(struct {
        fn run(context: Context) !void {
            try context.create("expression.db",
                \\CREATE TABLE whole(a, b DEFAULT CURRENT_TIMESTAMP, c DEFAULT (1 + 2));
                \\INSERT INTO whole(a) VALUES (1);
            );
            try testing.expectEqual(1, try context.expectSameTables("expression.db"));
            try context.create("short.db",
                \\CREATE TABLE short(a);
                \\INSERT INTO short VALUES (1);
                \\ALTER TABLE short ADD COLUMN b DEFAULT (5);
            );
            try testing.expectError(error.Unsupported, context.expectSameTables("short.db"));
        }
    }.run);
}

test "database: a rowid alias column is read as the rowid" {
    try Context.run(struct {
        fn run(context: Context) !void {
            try context.create("alias.db",
                \\CREATE TABLE middle(a, id INTEGER PRIMARY KEY, b);
                \\INSERT INTO middle VALUES ('x', -9223372036854775808, 1), ('y', 0, 2), ('z', 9223372036854775807, NULL);
                \\CREATE TABLE constraint_key(a, "Id" INTEGER, PRIMARY KEY("Id" DESC));
                \\INSERT INTO constraint_key VALUES ('x', 5), ('y', 3);
                \\CREATE TABLE not_alias(id INT PRIMARY KEY, a);
                \\INSERT INTO not_alias VALUES (7, 'x'), (NULL, 'y');
                \\CREATE TABLE descending(id INTEGER PRIMARY KEY DESC, a);
                \\INSERT INTO descending VALUES (7, 'x'), (NULL, 'y');
            );
            // It is stored as NULL.
            try testing.expectEqual(.null, std.meta.activeTag((try context.firstStoredRow("alias.db", "middle"))[1]));
            try testing.expectEqual(9, try context.expectSameTables("alias.db"));
        }
    }.run);
}

test "database: integers stored in a REAL column are read as reals" {
    try Context.run(struct {
        fn run(context: Context) !void {
            try context.create("real.db",
                \\CREATE TABLE t(r REAL, d DOUBLE, n NUMERIC, i INT, a);
                \\INSERT INTO t VALUES (1, 2.0, 3.0, 4.0, 5.0), (-5, 0.5, 0.5, 0.5, 0.5), (0, -0.0, 0, 0, 0.0),
                \\ (140737488355327, 140737488355328, 1e15, 1e15, 1e15), (9007199254740993, '12', '12', '12', '12'),
                \\ (NULL, 'word', x'01', 9e999, -9e999);
                \\CREATE TABLE keyed(v FLOAT, k REAL PRIMARY KEY) WITHOUT ROWID;
                \\INSERT INTO keyed VALUES (1, 2), (3, 0.5);
                \\CREATE TABLE strict_table(r REAL, a ANY) STRICT;
                \\INSERT INTO strict_table VALUES (1, 1), (2, 2.0), (0.5, '3');
            );
            // It is stored as an integer.
            try testing.expectEqualDeep(azito.record.Value{ .integer = 1 }, (try context.firstStoredRow("real.db", "t"))[0]);
            try testing.expectEqual(11, try context.expectSameTables("real.db"));
        }
    }.run);
}

test "database: a WITHOUT ROWID table is read forward in the order of its columns" {
    try Context.run(struct {
        fn run(context: Context) !void {
            try context.create("keyed.db",
                \\PRAGMA page_size = 512;
                \\CREATE TABLE deep(v, n INTEGER, k TEXT, PRIMARY KEY(k, n)) WITHOUT ROWID;
                \\WITH RECURSIVE w(i) AS (VALUES (1) UNION ALL SELECT i + 1 FROM w WHERE i < 2000)
                \\ INSERT INTO deep SELECT iif(i % 50, i, zeroblob(900 + i)), -i, 'key ' || (i * 37 % 100) FROM w;
                \\CREATE INDEX deep_v ON deep(v);
                \\CREATE TABLE mixed(a, b COLLATE nocase, c, d, PRIMARY KEY(c DESC, b, b COLLATE binary)) WITHOUT ROWID;
                \\INSERT INTO mixed VALUES (1, 'x', 1, 'p'), (2, 'X', 1, 'q'), (3, 'a', 2, NULL), (4, 'b', 1.5, x'00');
                \\CREATE TABLE integer_key(a, id INTEGER PRIMARY KEY) WITHOUT ROWID;
                \\INSERT INTO integer_key VALUES ('x', 5), ('y', -3);
            );
            try testing.expectEqual(2006, try context.expectSameTables("keyed.db"));

            var opened: Opened = undefined;
            try opened.init(context.space, "keyed.db");
            defer opened.deinit();
            var cursor = try (try opened.db.table("deep")).cursor();
            defer cursor.deinit();
            try testing.expect(try cursor.first());
            try testing.expectEqual(null, cursor.rowid());
            try testing.expectError(error.Unsupported, cursor.last());
            try testing.expectError(error.Unsupported, cursor.previous());
            try testing.expectError(error.Unsupported, cursor.seek(1));
        }
    }.run);
}

test "database: tables that need SQL are unsupported, but their stored bytes can be read" {
    try Context.run(struct {
        fn run(context: Context) !void {
            try context.create("unsupported.db",
                \\CREATE TABLE plain(a);
                \\CREATE TABLE computed(a, b AS (a + 1));
                \\CREATE TABLE kept(a, b AS (a + 1) STORED);
                \\CREATE VIRTUAL TABLE pages USING dbstat;
                \\CREATE VIEW seen AS SELECT * FROM plain;
                \\CREATE INDEX plain_a ON plain(a);
                \\INSERT INTO computed VALUES (41);
                \\INSERT INTO kept VALUES (41);
            );
            _ = try context.query("unsupported.db", schema_tests.allow_schema_changes ++
                \\INSERT INTO sqlite_schema VALUES ('table', 'broken', 'broken', 2, 'CREATE TABLE broken(a');
            );
            var opened: Opened = undefined;
            try opened.init(context.space, "unsupported.db");
            defer opened.deinit();
            _ = try opened.db.table("plain");
            for ([_][]const u8{ "computed", "kept", "pages", "broken" }) |name| {
                errdefer std.debug.print("{s}\n", .{name});
                try testing.expectError(error.Unsupported, opened.db.table(name));
            }
            for ([_][]const u8{ "seen", "plain_a", "none" }) |name| try testing.expectError(error.NoSuchTable, opened.db.table(name));

            const forty_one: azito.record.Value = .{ .integer = 41 };
            try testing.expectEqualDeep(&[_]azito.record.Value{forty_one}, try context.firstStoredRow("unsupported.db", "computed"));
            try testing.expectEqualDeep(&[_]azito.record.Value{ forty_one, .{ .integer = 42 } }, try context.firstStoredRow("unsupported.db", "kept"));
        }
    }.run);
}

test "database: a table is found by name when sqlite3 finds it" {
    try Context.run(struct {
        fn run(context: Context) !void {
            for (encodings) |encoding| {
                try context.create("names.db", try std.fmt.allocPrint(context.arena,
                    \\PRAGMA encoding = '{s}';
                    \\CREATE TABLE MixedCase(a);
                    \\CREATE TABLE "É t"(a);
                    \\CREATE TABLE "表[1]"(a);
                    \\
                , .{encoding}));
                var opened: Opened = undefined;
                try opened.init(context.space, "names.db");
                defer opened.deinit();
                var found_count: usize = 0;
                for ([_][]const u8{ "MixedCase", "mixedcase", "MIXEDCASE", "MixedCase ", "Mixed", "É t", "É T", "é t", "表[1]", "表{1}", "" }) |name| {
                    errdefer std.debug.print("{s}: {s}\n", .{ encoding, name });
                    const answer = try context.query("names.db", try std.fmt.allocPrint(context.arena, "SELECT count(*) FROM pragma_table_xinfo('{s}');\n", .{name}));
                    if (opened.db.table(name)) |_| {
                        found_count += 1;
                        try testing.expectEqualStrings("1\n", answer);
                    } else |err| {
                        try testing.expectEqual(error.NoSuchTable, err);
                        try testing.expectEqualStrings("0\n", answer);
                    }
                }
                try testing.expectEqual(6, found_count);
            }
        }
    }.run);
}

test "database: text is given both in the encoding of the file and in UTF-8" {
    try Context.run(struct {
        fn run(context: Context) !void {
            // The last one has a character that is a surrogate pair in UTF-16.
            const texts = [_][]const u8{ "abc", "", "é漢字", "😀~" };
            for (encodings) |encoding| {
                errdefer std.debug.print("{s}\n", .{encoding});
                var sql: Io.Writer.Allocating = .init(context.arena);
                try sql.writer.print("PRAGMA encoding = '{s}';\nCREATE TABLE t(a);\n", .{encoding});
                for (texts) |text| try sql.writer.print("INSERT INTO t VALUES ('{s}');\n", .{text});
                try context.create("text.db", sql.written());
                try testing.expectEqual(texts.len, try context.expectSameTables("text.db"));

                var opened: Opened = undefined;
                try opened.init(context.space, "text.db");
                defer opened.deinit();
                var cursor = try (try opened.db.table("t")).cursor();
                defer cursor.deinit();
                for (texts, 1..) |text, rowid| {
                    try testing.expectEqual(.exact, try cursor.seek(@intCast(rowid)));
                    const value = (try cursor.readRow())[0].text;
                    try testing.expectEqualStrings(text, try value.toUtf8(context.arena));
                    const is_utf8 = std.mem.eql(u8, encoding, "UTF-8");
                    try testing.expectEqual(is_utf8 or text.len == 0, std.mem.eql(u8, text, value.bytes));
                }
            }
        }
    }.run);
}

test "database: seeking by rowid stops at the row sqlite3 finds" {
    try Context.run(struct {
        fn run(context: Context) !void {
            try context.create("seek.db",
                \\PRAGMA page_size = 512;
                \\CREATE TABLE t(id INTEGER PRIMARY KEY, v);
                \\WITH RECURSIVE n(i) AS (VALUES (-500) UNION ALL SELECT i + 1 FROM n WHERE i < 500)
                \\ INSERT INTO t SELECT i * 10, 'row ' || i FROM n;
            );
            var opened: Opened = undefined;
            try opened.init(context.space, "seek.db");
            defer opened.deinit();
            var cursor = try (try opened.db.table("t")).cursor();
            defer cursor.deinit();
            var script: Io.Writer.Allocating = .init(context.arena);
            var actual: Io.Writer.Allocating = .init(context.arena);
            for ([_]i64{ std.math.minInt(i64), -5001, -5000, -4999, -1, 0, 1, 1230, 1234, 4999, 5000, 5001, std.math.maxInt(i64) }) |wanted| {
                try script.writer.print("SELECT ifnull((SELECT id || '|' || (id = {0d}) || '|' || v FROM t WHERE rowid >= {0d} ORDER BY rowid LIMIT 1), 'none');\n", .{wanted});
                const found = try cursor.seek(wanted);
                if (found == .none) {
                    try actual.writer.writeAll("none\n");
                    continue;
                }
                const row = try cursor.readRow();
                try testing.expectEqualDeep(Value{ .integer = cursor.rowid().? }, row[0]);
                try actual.writer.print("{d}|{d}|{s}\n", .{ row[0].integer, @intFromBool(found == .exact), row[1].text.bytes });
            }
            try dump.compare(try context.query("seek.db", script.written()), actual.written(), context.log);
        }
    }.run);
}

test "database: a file of size zero opens without tables and stays empty" {
    try Context.run(struct {
        fn run(context: Context) !void {
            try context.space.dir.writeFile(context.space.io, .{ .sub_path = "empty.db", .data = "" });
            try testing.expectEqual(0, try context.expectSameTables("empty.db"));
            try testing.expectEqual(0, (try context.space.dir.statFile(context.space.io, "empty.db", .{})).size);
        }
    }.run);
}

/// A statement that adds rows 1 to `count` to `t`, which has an integer primary key and one other column.
fn insertRows(comptime count: []const u8) []const u8 {
    return "INSERT INTO t(v) WITH RECURSIVE n(i) AS (VALUES (1) UNION ALL SELECT i + 1 FROM n WHERE i < " ++ count ++ ") SELECT 'row ' || i FROM n;\n";
}

test "database: rows that sqlite3 adds while the file is open are read" {
    try Context.run(struct {
        fn run(context: Context) !void {
            try context.create("live.db", "PRAGMA auto_vacuum = FULL;\nCREATE TABLE t(id INTEGER PRIMARY KEY, v);\n" ++ (comptime insertRows("3")));
            var opened: Opened = undefined;
            try opened.init(context.space, "live.db");
            defer opened.deinit();
            const table = try opened.db.table("t");
            try testing.expectEqual(3, try context.expectSameOpened(opened.db, "live.db"));

            // A change inside a page, one that makes the file grow, and one that makes it shrink.
            for ([_]struct { []const u8, usize, std.math.Order }{
                .{ "INSERT INTO t VALUES (10, 'ten');", 4, .eq },
                .{ insertRows("5000"), 5004, .gt },
                .{ "INSERT INTO t(v) VALUES (zeroblob(100000));", 5005, .gt },
                .{ "DELETE FROM t WHERE id > 2000;", 1994, .lt },
            }) |case| {
                errdefer std.debug.print("{s}\n", .{case[0]});
                const old_size = try opened.file.size();
                _ = try context.query("live.db", case[0]);
                try testing.expectEqual(case[2], std.math.order(try opened.file.size(), old_size));
                try testing.expectEqual(case[1], try context.expectSameOpened(opened.db, "live.db"));
                // The definition of the table is the same, so the table chosen earlier can still be read.
                var cursor = try table.cursor();
                defer cursor.deinit();
                try testing.expect(try cursor.last());
            }
        }
    }.run);
}

test "database: tables and indexes that sqlite3 creates while the file is open are listed and read" {
    try Context.run(struct {
        fn run(context: Context) !void {
            // Start by opening a file of size 0.
            try context.create("live.db", "");
            var opened: Opened = undefined;
            try opened.init(context.space, "live.db");
            defer opened.deinit();
            for ([_]struct { []const u8, usize, usize }{
                .{ "", 0, 0 },
                .{ "CREATE TABLE t(id INTEGER PRIMARY KEY, v);\n" ++ (comptime insertRows("1000")), 1, 1000 },
                .{ "CREATE INDEX t_v ON t(v); CREATE TABLE u(k TEXT PRIMARY KEY, v) WITHOUT ROWID; INSERT INTO u VALUES ('b', 1), ('a', 2);", 3, 1002 },
                .{ "CREATE TABLE plain(a UNIQUE, b DEFAULT 7); INSERT INTO plain(a) VALUES (1.5); CREATE VIEW seen AS SELECT * FROM t;", 6, 1003 },
                .{ "ALTER TABLE u ADD COLUMN later DEFAULT 'x'; ALTER TABLE t RENAME TO renamed;", 6, 1003 },
                .{ "DROP INDEX t_v; DROP TABLE u;", 4, 1001 },
            }) |case| {
                errdefer std.debug.print("{s}\n", .{case[0]});
                _ = try context.query("live.db", case[0]);
                try context.expectSameEntries(opened.db, "live.db");
                try testing.expectEqual(case[1], (try opened.db.entries()).len);
                try testing.expectEqual(case[2], try context.expectSameOpened(opened.db, "live.db"));
            }
        }
    }.run);
}

test "database: a file that sqlite3 vacuums to another page size while it is open is read" {
    try Context.run(struct {
        fn run(context: Context) !void {
            try context.create("live.db", "PRAGMA page_size = 4096;\nCREATE TABLE t(id INTEGER PRIMARY KEY, v);\nCREATE INDEX t_v ON t(v);\n" ++
                (comptime insertRows("2000")) ++ "INSERT INTO t(v) VALUES (zeroblob(70000));\n");
            var opened: Opened = undefined;
            try opened.init(context.space, "live.db");
            defer opened.deinit();
            try testing.expectEqual(2001, try context.expectSameOpened(opened.db, "live.db"));

            // Change only the page size, only the reserved bytes, and both. The reserve can only be raised, and in some versions it does not start at 0.
            const least_reserved = (try azito.header.read(opened.file)).?.reserved;
            for ([_]struct { u32, u8 }{ .{ 512, 0 }, .{ 65536, 0 }, .{ 65536, 40 }, .{ 1024, 40 }, .{ 8192, 60 } }) |case| {
                const page_size = case[0];
                const reserved = @max(case[1], least_reserved);
                errdefer std.debug.print("page size {d}, reserved {d}\n", .{ page_size, reserved });
                const table = try opened.db.table("t");
                // The sqlite3 3.54.0 from Apple refuses to change both in one `VACUUM`. To change both, change only the page size first.
                // azito does not read between the two, so to it both seem to change at once.
                const before = (try azito.header.read(opened.file)).?;
                const changes_both = page_size != before.page_size and reserved != before.reserved;
                const vacuums = [_]u8{ before.reserved, reserved };
                for (vacuums[if (changes_both) 0 else 1..]) |step_reserved| {
                    // `PRAGMA page_size` sets the requested reserve back to 0, so it comes first.
                    _ = try context.query("live.db", try std.fmt.allocPrint(
                        context.arena,
                        "PRAGMA page_size = {d};\n.filectrl reserve_bytes {d}\nVACUUM;\n",
                        .{ page_size, step_reserved },
                    ));
                    // Look in the file to make sure that it really changed.
                    const header = (try azito.header.read(opened.file)).?;
                    try testing.expectEqual(page_size, header.page_size);
                    try testing.expectEqual(step_reserved, header.reserved);
                }

                try testing.expectError(error.SchemaChanged, table.cursor());
                try context.expectSameEntries(opened.db, "live.db");
                try testing.expectEqual(2001, try context.expectSameOpened(opened.db, "live.db"));
            }
        }
    }.run);
}
