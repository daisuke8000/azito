//! The API for other programs. Opens a file for reading only, and reads the rows of tables with the
//! same values as `SELECT *` in sqlite3.
//!
//! The shared lock is held only during a read. In that time other connections can read the file but
//! not rewrite it. A file in WAL mode can be rewritten even under the shared lock, so the exclusive
//! lock is held instead. In that time other connections can neither open nor read it. The exclusive
//! lock cannot be placed on a file without write permission. Such a file is read under the shared
//! lock, and `Database.mayRaceWithWal` becomes true.
//!
//! Content rewritten between reads is noticed from the header values the next time the lock is
//! taken, and the new content is read. In WAL mode the header values do not always change, so pages
//! are read again every time the lock is taken. If the schema or the page size has changed, the
//! list of tables is read again too. A table chosen before that is refused with
//! `error.SchemaChanged`, so choose it again.
//!
//! Journals are not rolled back, and the WAL is not read. Whether either one still holds content
//! that is needed is checked every time the lock is taken, and such a file is refused with
//! `error.HotJournal` or `error.WalMode`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Column = @import("create_table.zig").Column;
const Definition = @import("create_table.zig").Definition;
const Entry = @import("schema.zig").Entry;
const FaultStorage = @import("fault_storage.zig").FaultStorage;
const Found = @import("cursor.zig").Found;
const Header = @import("header.zig").Header;
const header_reader = @import("header.zig");
const IndexCursor = @import("index_cursor.zig").IndexCursor;
const mem_storage = @import("mem_storage.zig");
const missingValue = @import("default_value.zig").missingValue;
const number = @import("number.zig");
const Pager = @import("pager.zig").Pager;
const PagerError = @import("pager.zig").Error;
const read_start = @import("read_start.zig");
const record = @import("record.zig");
const schema_reader = @import("schema.zig");
const Storage = @import("storage.zig").Storage;
const TableCursor = @import("cursor.zig").Cursor;
const text = @import("text.zig");
const TextEncoding = @import("header.zig").TextEncoding;
const tree_fixture = @import("tree_fixture.zig");
const testing = std.testing;

/// A database opened for reading only. Must not be used from several threads at once.
///
/// Do not read a file through `OsStorage` while libsqlite3 has it open in the same process. That
/// drops the locks of libsqlite3 and can lose data. See `OsStorage`.
///
/// A row that is older than a column added with `ALTER TABLE` gets the default of that column, with
/// the same value as in sqlite3 3.55. Versions up to 3.54 give different text for some defaults,
/// such as a decimal number in a TEXT column.
pub const Database = struct {
    gpa: Allocator,
    file: Storage,
    cache_pages: usize,
    /// null for a file of size 0.
    contents: ?Contents = null,
    /// Every list that was read. The last one is the current list. There is none if the file had
    /// size 0 when it was opened. Lists and tables that were handed out point into these, so old
    /// ones are kept until `close` too.
    schemas: std.ArrayList(schema_reader.Schema) = .empty,
    /// The number of cursors not yet passed to `deinit`. The lock is held while there is at least
    /// one.
    cursor_count: usize = 0,
    /// What was learned the last time the lock was taken.
    last_report: read_start.Report = .{},

    const Contents = struct {
        /// The header from when `pager` and the current list were read.
        header: Header,
        pager: Pager,
    };

    /// What can be chosen when opening.
    pub const Options = struct {
        /// The maximum number of pages kept in memory. At least 1. A cursor that points to a row
        /// keeps as many pages borrowed as the tree is deep (20 at most), and one more while it
        /// reads a large row. If there is not enough room, moving or reading gives
        /// `error.CacheFull`.
        cache_pages: usize = 256,
        /// If given, what was learned while opening is written here, even on failure. Not used
        /// after `open` returns. When opening fails, `mayRaceWithWal` cannot be asked, so this is
        /// where to find out that a race with the WAL may be the reason.
        report: ?*read_start.Report = null,
    };

    /// The errors of opening.
    pub const OpenError = read_start.Error || schema_reader.Error;

    /// The errors of creating a cursor.
    pub const CursorError = OpenError || error{
        /// Another connection changed the schema after the table was chosen. Choose it again with
        /// `table` to read it.
        SchemaChanged,
    };

    /// The errors of choosing a table.
    pub const TableError = OpenError || error{
        /// There is no table with that name. This is also given for the name of a view or an index.
        NoSuchTable,
        /// A virtual table, a table with generated columns, or a table whose statement cannot be
        /// read. The content bytes can be read with lower-level parts such as `cursor`.
        Unsupported,
        /// The root page number of the table cannot belong to a table.
        Corrupt,
    };

    /// Opens `file`. A file of size 0 becomes a database without tables. Nothing is written to
    /// `file`. The caller closes `file` after `close`. Locks are taken and released on `file`, so
    /// do not pass it to another `Database` or to `check` until `close`. While another connection
    /// is rewriting the file, returns `error.Busy` without waiting. For a file in WAL mode,
    /// `error.Busy` is returned while anyone holds a lock, including other handles in the same
    /// process.
    pub fn open(gpa: Allocator, file: Storage, options: Options) OpenError!*Database {
        if (options.report) |report| report.* = .{};
        const self = try gpa.create(Database);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .file = file, .cache_pages = options.cache_pages };
        errdefer self.schemas.deinit(gpa);
        defer if (options.report) |report| {
            report.* = self.last_report;
        };
        try self.acquire();
        self.release();
        return self;
    }

    /// Takes the lock and catches up with the current content of the file. While there is a cursor,
    /// does nothing: the lock is already held, and the content must not be replaced in the middle
    /// of a read. Call `release` when done. On failure, no lock is left.
    fn acquire(self: *Database) OpenError!void {
        if (self.cursor_count > 0) return;
        // This is kept on failure too. A race during the read may be why the file looked broken.
        const found = try read_start.begin(self.file, &self.last_report);
        errdefer self.release();
        const salvaged = found orelse return self.refresh(null);
        if (!salvaged.page_count_fits) return error.Corrupt;
        try self.refresh(salvaged.header);
    }

    /// Whether the exclusive lock could not be taken although the file was in WAL mode, the last
    /// time reading started. This happens with a file without write permission. If true, what was
    /// read since then may mix old and new pages, and errors such as `error.Corrupt` may come from
    /// that too. It does not change while there is a cursor. It is updated by opening, getting the
    /// list, choosing a table, or creating the first cursor.
    pub fn mayRaceWithWal(self: *const Database) bool {
        return self.last_report.may_race_with_wal;
    }

    /// Releases the lock if no cursor is left. The content that was read is correct even if the
    /// release fails, so that is not an error. A remaining lock is dropped when `file` is closed.
    fn release(self: *Database) void {
        if (self.cursor_count == 0) self.file.unlock(.none) catch {};
    }

    /// If the current header `found` differs from the one at the previous read, discards the old
    /// pages and, if needed, reads the list again. On failure, the header in `contents` stays as it
    /// was, so the next call notices the change again.
    fn refresh(self: *Database, found: ?Header) OpenError!void {
        std.debug.assert(self.cursor_count == 0);
        const header = found orelse {
            const contents = if (self.contents) |*contents| contents else return;
            try self.schemas.append(self.gpa, .{ .arena = .init(self.gpa), .entries = &.{} });
            contents.pager.deinit();
            self.contents = null;
            return;
        };
        if (self.contents) |*contents| {
            const old = contents.header;
            // Outside WAL mode, every rewrite changes `change_counter`.
            if (!header.usesWal() and std.meta.eql(header, old)) return;
            // Anything that changes the list or a root page, such as creating or dropping a table
            // or `VACUUM`, changes `schema_cookie`.
            if (header.schema_cookie == old.schema_cookie and
                header.page_size == old.page_size and
                header.reserved == old.reserved and
                header.text_encoding == old.text_encoding)
            {
                contents.pager.forget(header.page_count);
                contents.header = header;
                return;
            }
            // Make room first, so that together with the new cache `cache_pages` is not exceeded.
            contents.pager.forget(old.page_count);
        }
        try self.schemas.ensureUnusedCapacity(self.gpa, 1);
        var pager: Pager = .init(self.gpa, self.file, header, self.cache_pages);
        errdefer pager.deinit();
        const schema = try schema_reader.read(self.gpa, &pager, header);
        if (self.contents) |*contents| contents.pager.deinit();
        self.contents = .{ .header = header, .pager = pager };
        self.schemas.appendAssumeCapacity(schema);
    }

    /// Frees all memory. Call `deinit` on every cursor first. Lists, tables, and column names
    /// cannot be used from here on either.
    pub fn close(self: *Database) void {
        std.debug.assert(self.cursor_count == 0);
        if (self.contents) |*contents| contents.pager.deinit();
        for (self.schemas.items) |schema| schema.deinit();
        self.schemas.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    /// Returns the list of tables, indexes, views, and triggers, in the order they are stored in
    /// `sqlite_schema`. It gives the kind, the name, the table it belongs to, the root page, and
    /// the statement that created it. `sqlite_schema` itself is not included. The list is as of
    /// this call and does not include later changes; call this again to see them. Lists returned
    /// earlier can also be used until `close`, so memory grows by one list each time the schema
    /// changes. While another connection is rewriting the file, returns `error.Busy` without
    /// waiting.
    pub fn entries(self: *Database) OpenError![]const Entry {
        try self.acquire();
        defer self.release();
        return self.currentEntries();
    }

    fn currentEntries(self: *const Database) []const Entry {
        return if (self.schemas.getLastOrNull()) |schema| schema.entries else &.{};
    }

    /// Chooses a table by name. As in sqlite3, the case of ASCII letters is ignored, but not that
    /// of other characters. `name` is UTF-8. As with `entries`, the list is as of this call.
    pub fn table(self: *Database, name: []const u8) TableError!Table {
        for (try self.entries()) |*entry| {
            const kind = switch (entry.object) {
                .table => |*kind| kind,
                .index, .view, .trigger => continue,
            };
            if (!std.ascii.eqlIgnoreCase(entry.name, name)) continue;
            const definition = switch (kind.*) {
                .definition => |*definition| definition,
                .virtual, .unreadable => return error.Unsupported,
            };
            if (definition.hasGenerated()) return error.Unsupported;
            // Page 1 is always the root of `sqlite_schema`. A number that is too large is refused
            // by the cursor.
            if (entry.root_page < 2) return error.Corrupt;
            return .{ .database = self, .entry = entry, .definition = definition, .schema_count = self.schemas.items.len };
        }
        return error.NoSuchTable;
    }
};

/// A chosen table. It may be copied. Its name and columns can be used until `Database.close`. After
/// another connection changes the schema, no cursor can be created from it, so choose the table
/// again with `Database.table`.
pub const Table = struct {
    database: *Database,
    entry: *const Entry,
    definition: *const Definition,
    /// The length of `Database.schemas` when the table was chosen. If the current length differs,
    /// the list has been read again.
    schema_count: usize,

    /// The name as created, with its original case.
    pub fn name(self: Table) []const u8 {
        return self.entry.name;
    }

    /// The columns in the order of `SELECT *`. The values from `Cursor.readRow` are in this order
    /// too.
    pub fn columns(self: Table) []const Column {
        return self.definition.columns;
    }

    /// Creates a cursor on this table. Call `Cursor.deinit` when done with it. Until then, other
    /// connections cannot rewrite the file, and in WAL mode they cannot read it either. If one is
    /// rewriting the file at the time of this call, returns `error.Busy` without waiting. If there
    /// are no other cursors, changes made since the last read become visible. If the schema of any
    /// table has changed since this table was chosen, returns `error.SchemaChanged`.
    pub fn cursor(self: Table) Database.CursorError!Cursor {
        const database = self.database;
        try database.acquire();
        errdefer database.release();
        if (self.schema_count != database.schemas.items.len) return error.SchemaChanged;
        const contents = &database.contents.?; // The list of a file of size 0 has no tables.
        database.cursor_count += 1;
        const usable_size = contents.header.usableSize();
        const root = self.entry.root_page;
        return .{
            .table = self,
            .arena = .init(database.gpa),
            .tree = if (self.definition.without_rowid)
                .{ .keys = .init(&contents.pager, usable_size, root) }
            else
                .{ .rows = .init(&contents.pager, usable_size, root) },
        };
    }
};

/// Points to one row of a table. A new cursor points to no row.
///
/// Rows are in rowid order in an ordinary table, and in primary key order in a `WITHOUT ROWID`
/// table. On a `WITHOUT ROWID` table, only `first` and `next` can move the cursor. The other moves
/// give `error.Unsupported`.
pub const Cursor = struct {
    table: Table,
    tree: Tree,
    /// Owns the values of the current row.
    arena: std.heap.ArenaAllocator,

    const Tree = union(enum) {
        rows: TableCursor,
        /// A `WITHOUT ROWID` table is stored in a tree of the same form as an index.
        keys: IndexCursor,
    };

    /// The maximum amount of memory kept for the next row, so that the memory of a large row is not
    /// held after it has been read.
    const retained_size = 64 * 1024;

    /// The errors of moving and of reading rows. A broken file gives `error.Corrupt`.
    pub const Error = PagerError || error{
        /// A move that is not possible on a `WITHOUT ROWID` table, or a value missing from the row
        /// whose default is an expression.
        Unsupported,
    };

    /// Returns the borrowed pages and the memory. The last cursor also releases the lock. Call it
    /// before `Database.close`.
    pub fn deinit(self: *Cursor) void {
        switch (self.tree) {
            inline else => |*tree| tree.deinit(),
        }
        self.arena.deinit();
        const database = self.table.database;
        database.cursor_count -= 1;
        database.release();
        self.* = undefined;
    }

    /// Moves to the first row. Returns false if there are no rows.
    pub fn first(self: *Cursor) Error!bool {
        return switch (self.tree) {
            inline else => |*tree| tree.first(),
        };
    }

    /// Moves to the last row. Returns false if there are no rows.
    pub fn last(self: *Cursor) Error!bool {
        return switch (self.tree) {
            .rows => |*tree| tree.last(),
            .keys => error.Unsupported,
        };
    }

    /// Moves to the next row. Past the end, returns false and the cursor points to no row. If it
    /// already points to no row, returns false without moving.
    pub fn next(self: *Cursor) Error!bool {
        return switch (self.tree) {
            inline else => |*tree| tree.next(),
        };
    }

    /// Moves to the previous row. Otherwise the same as `next`.
    pub fn previous(self: *Cursor) Error!bool {
        return switch (self.tree) {
            .rows => |*tree| tree.previous(),
            .keys => error.Unsupported,
        };
    }

    /// Moves to the row with the smallest rowid that is `wanted` or larger. The result tells
    /// whether that exact row exists.
    pub fn seek(self: *Cursor, wanted: i64) Error!Found {
        return switch (self.tree) {
            .rows => |*tree| tree.seek(wanted),
            .keys => error.Unsupported,
        };
    }

    /// The rowid of the current row. null for a `WITHOUT ROWID` table. Can be called only while the
    /// cursor points to a row.
    pub fn rowid(self: *const Cursor) ?i64 {
        return switch (self.tree) {
            .rows => |*tree| tree.currentRowid(),
            .keys => null,
        };
    }

    /// Returns the values of the current row in the order of `Table.columns`. Can be called only
    /// while the cursor points to a row. The result can be used until the cursor moves, `readRow`
    /// is called again, or `deinit` is called.
    pub fn readRow(self: *Cursor) Error![]const Value {
        _ = self.arena.reset(.{ .retain_with_limit = retained_size }); // It can still be used even if nothing could be retained.
        const arena = self.arena.allocator();
        const definition = self.table.definition;
        const encoding = self.table.database.contents.?.header.text_encoding orelse .utf8;

        const content = switch (self.tree) {
            inline else => |*tree| try tree.readContent(arena), // `arena` frees everything together, so `deinit` is not needed.
        };
        const stored = try arena.alloc(?record.Value, definition.columns.len);
        @memset(stored, null);
        var reader: record.Reader = try .init(content.bytes);
        for (definition.record_columns) |index| {
            const value = try reader.next() orelse break;
            // When the primary key of a `WITHOUT ROWID` table stores the same column twice with
            // different collations, use the first one.
            if (stored[index] == null) stored[index] = value;
        }

        const values = try arena.alloc(Value, definition.columns.len);
        for (values, stored, definition.columns, 0..) |*value, found, column, i| {
            if (definition.rowid_alias == i) {
                value.* = .{ .integer = self.rowid().? }; // Only tables with rowids have an alias.
            } else if (found) |bytes| {
                value.* = present(bytes, column, encoding);
            } else {
                value.* = present(try encode(arena, try missingValue(arena, column), encoding), column, encoding);
            }
        }
        return values;
    }

    /// Converts a value of a row to the form shown to the caller.
    fn present(value: record.Value, column: Column, encoding: TextEncoding) Value {
        return switch (value) {
            .null => .null,
            // To save space, sqlite3 stores a real number in a REAL column as an integer when the
            // two are equal.
            .integer => |integer| if (column.affinity == .real) .{ .real = @floatFromInt(integer) } else .{ .integer = integer },
            .real => |real| .{ .real = real },
            .text => |bytes| .{ .text = .{ .bytes = bytes, .encoding = encoding } },
            .blob => |bytes| .{ .blob = bytes },
        };
    }

    /// Converts UTF-8 text to the encoding of the file.
    fn encode(arena: Allocator, value: record.Value, encoding: TextEncoding) Allocator.Error!record.Value {
        return switch (value) {
            .text => |bytes| .{ .text = switch (encoding) {
                .utf8 => bytes,
                .utf16le => try text.utf8ToUtf16(arena, bytes, .little),
                .utf16be => try text.utf8ToUtf16(arena, bytes, .big),
            } },
            .null, .integer, .real, .blob => value,
        };
    }
};

/// One value of a row, the same as `SELECT *` returns.
pub const Value = union(enum) {
    null,
    integer: i64,
    real: f64,
    text: Text,
    blob: []const u8,
};

/// A text value.
pub const Text = struct {
    /// Bytes in the encoding of the file.
    bytes: []const u8,
    encoding: TextEncoding,

    /// Returns the text converted to UTF-8. The caller frees the returned bytes with `gpa`.
    /// Unpaired surrogates in UTF-16 become U+FFFD. Text that is already UTF-8 is copied as it is,
    /// without checking that it is valid.
    pub fn toUtf8(self: Text, gpa: Allocator) Allocator.Error![]u8 {
        return text.toUtf8(gpa, self.bytes, self.encoding);
    }
};

/// A small file made of tables.
const Fixture = struct {
    clock: mem_storage.ManualClock,
    prng: std.Random.DefaultPrng,
    mem: mem_storage.MemStorage,
    file: Storage,

    /// The statement that created the table, and its tree. The trees are placed in order from page
    /// 2 on.
    const TableSource = struct { sql: []const u8, node: tree_fixture.Node = .{ .rows = &.{} } };

    /// Every table gets a one-letter name: `t`, `u`, and so on.
    fn init(self: *Fixture, tables: []const TableSource) !void {
        self.clock = .{};
        self.prng = .init(0);
        self.mem = .init(testing.allocator, self.clock.clock(), self.prng.random());
        errdefer self.mem.deinit();
        self.file = try self.mem.open();
        errdefer self.file.close();
        if (tables.len == 0) return;

        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const rows = try arena.allocator().alloc([]const u8, tables.len);
        var bytes: [tree_fixture.test_page_size]u8 = @splat(0);
        for (rows, tables, 0..) |*row, source, i| {
            row.* = try schemaRow(arena.allocator(), "tuvw"[i..][0..1], @intCast(i + 2), source.sql);
            tree_fixture.writeNode(&bytes, 0, source.node);
            try self.file.writeAt(&bytes, (i + 1) * bytes.len);
        }
        tree_fixture.writeNode(&bytes, header_reader.len, .{ .rows = rows });
        @memset(bytes[0..header_reader.len], 0);
        bytes[0..16].* = "SQLite format 3\x00".*;
        std.mem.writeInt(u16, bytes[16..18], bytes.len, .big);
        bytes[18..24].* = .{ 1, 1, tree_fixture.test_page_size - tree_fixture.test_usable_size, 64, 32, 32 };
        try self.file.writeAt(&bytes, 0);
    }

    /// The row of a table in `sqlite_schema`.
    fn schemaRow(arena: Allocator, name: []const u8, root: u8, sql: []const u8) ![]const u8 {
        var row: std.ArrayList(u8) = .empty;
        try row.appendSlice(arena, &.{ 0, 13 + 2 * 5, 15, 15, 1 });
        var buffer: [number.max_varint_len]u8 = undefined;
        try row.appendSlice(arena, number.writeVarint(&buffer, 13 + 2 * sql.len));
        row.items[0] = @intCast(row.items.len);
        try row.print(arena, "table{s}{s}{c}{s}", .{ name, name, root, sql });
        return row.items;
    }

    fn deinit(self: *Fixture) void {
        self.file.close();
        self.mem.deinit();
    }
};

test "database: an empty file has no tables" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{});
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    try testing.expectEqual(0, (try db.entries()).len);
    try testing.expectError(error.NoSuchTable, db.table("t"));
    try testing.expectEqual(0, try fixture.file.size());
}

test "database: rows are read with the values of SELECT *" {
    var fixture: Fixture = undefined;
    // The first row holds NULL, the integer 7, the integer 2, and the text `x`. The second row has
    // only the first two values.
    try fixture.init(&.{.{
        .sql = "CREATE TABLE t(id INTEGER PRIMARY KEY, n, r REAL, s DEFAULT 'd')",
        .node = .{ .rows = &.{ "\x05\x00\x01\x01\x0f\x07\x02x", "\x03\x00\x01\x08" } },
    }});
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    const table = try db.table("T");
    try testing.expectEqualStrings("t", table.name());
    try testing.expectEqual(4, table.columns().len);
    var cursor = try table.cursor();
    defer cursor.deinit();

    try testing.expect(try cursor.first());
    try testing.expectEqual(1, cursor.rowid());
    try testing.expectEqualDeep(&[_]Value{
        .{ .integer = 1 }, .{ .integer = 7 }, .{ .real = 2 }, .{ .text = .{ .bytes = "x", .encoding = .utf8 } },
    }, try cursor.readRow());
    try testing.expect(try cursor.next());
    try testing.expectEqualDeep(&[_]Value{
        .{ .integer = 2 }, .{ .integer = 8 }, .null, .{ .text = .{ .bytes = "d", .encoding = .utf8 } },
    }, try cursor.readRow());
    try testing.expect(!try cursor.next());
}

test "database: tables that cannot be read right are refused by name" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{
        .{ .sql = "CREATE TABLE t(a, b AS (a))" },
        .{ .sql = "CREATE TABLE u(a, b AS (a) STORED)" },
        .{ .sql = "CREATE VIRTUAL TABLE v USING m" },
        .{ .sql = "CREATE TABLE w(a" },
    });
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    try testing.expectEqual(4, (try db.entries()).len);
    for ([_][]const u8{ "t", "u", "v", "w" }) |name| try testing.expectError(error.Unsupported, db.table(name));
    try testing.expectError(error.NoSuchTable, db.table("x"));
    try testing.expectError(error.NoSuchTable, db.table(""));
}

test "database: a tree of the wrong kind or a broken row is corrupt" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{
        .{ .sql = "CREATE TABLE t(a)", .node = .index_leaf },
        .{ .sql = "CREATE TABLE u(a PRIMARY KEY) WITHOUT ROWID" },
        .{ .sql = "CREATE TABLE v(a)", .node = .{ .rows = &.{"\x02\x0f"} } },
    });
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    for ([_][]const u8{ "t", "u" }) |name| {
        var cursor = try (try db.table(name)).cursor();
        defer cursor.deinit();
        try testing.expectError(error.Corrupt, cursor.first());
    }
    var cursor = try (try db.table("v")).cursor();
    defer cursor.deinit();
    try testing.expect(try cursor.first());
    try testing.expectError(error.Corrupt, cursor.readRow());
}

test "database: a row with bytes left after its last value is corrupt" {
    var fixture: Fixture = undefined;
    // As many values as columns, fewer values, and no values.
    try fixture.init(&.{.{
        .sql = "CREATE TABLE t(a, b)",
        .node = .{ .rows = &.{ "\x03\x01\x01\x05\x06\x07", "\x02\x01\x05\x06", "\x01\x05" } },
    }});
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    var cursor = try (try db.table("t")).cursor();
    defer cursor.deinit();
    try testing.expect(try cursor.first());
    for (0..3) |i| {
        errdefer std.debug.print("row {d}\n", .{i});
        for (0..2) |_| try testing.expectError(error.Corrupt, cursor.readRow());
        try testing.expectEqual(i < 2, try cursor.next());
    }
}

test "database: a row may have fewer or more values than the table has columns" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{.{
        .sql = "CREATE TABLE t(a, b DEFAULT 4)",
        .node = .{ .rows = &.{ "\x01", "\x02\x01\x05", "\x04\x01\x01\x01\x05\x06\x07" } },
    }});
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    var cursor = try (try db.table("t")).cursor();
    defer cursor.deinit();
    try testing.expect(try cursor.first());
    try testing.expectEqualDeep(&[_]Value{ .null, .{ .integer = 4 } }, try cursor.readRow());
    try testing.expect(try cursor.next());
    try testing.expectEqualDeep(&[_]Value{ .{ .integer = 5 }, .{ .integer = 4 } }, try cursor.readRow());
    try testing.expect(try cursor.next());
    try testing.expectEqualDeep(&[_]Value{ .{ .integer = 5 }, .{ .integer = 6 } }, try cursor.readRow());
    try testing.expect(!try cursor.next());
}

test "database: an old row without a value for an expression default is refused, and other rows are read" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{.{
        .sql = "CREATE TABLE t(a, b DEFAULT CURRENT_TIME)",
        .node = .{ .rows = &.{ "\x02\x09", "\x03\x09\x08" } },
    }});
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    var cursor = try (try db.table("t")).cursor();
    defer cursor.deinit();
    try testing.expect(try cursor.first());
    try testing.expectError(error.Unsupported, cursor.readRow());
    try testing.expect(try cursor.next());
    try testing.expectEqualDeep(&[_]Value{ .{ .integer = 1 }, .{ .integer = 0 } }, try cursor.readRow());
}

test "database: a table without a rowid only moves forward" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{.{
        .sql = "CREATE TABLE t(a, k PRIMARY KEY) WITHOUT ROWID",
        .node = .{ .index_items = &.{ "\x03\x01\x09\x05", "\x03\x01\x08\x06" } },
    }});
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    var cursor = try (try db.table("t")).cursor();
    defer cursor.deinit();
    try testing.expect(try cursor.first());
    try testing.expectEqual(null, cursor.rowid());
    try testing.expectError(error.Unsupported, cursor.last());
    try testing.expectError(error.Unsupported, cursor.previous());
    try testing.expectError(error.Unsupported, cursor.seek(0));
    // Even after a refused move, the cursor still points to the same row.
    try testing.expectEqualDeep(&[_]Value{ .{ .integer = 1 }, .{ .integer = 5 } }, try cursor.readRow());
    try testing.expect(try cursor.next());
    try testing.expectEqualDeep(&[_]Value{ .{ .integer = 0 }, .{ .integer = 6 } }, try cursor.readRow());
    try testing.expect(!try cursor.next());
}

/// Opens the database and reads every row.
fn readEverything(gpa: Allocator, file: Storage) !void {
    const db: *Database = try .open(gpa, file, .{});
    defer db.close();
    var cursor = try (try db.table("t")).cursor();
    defer cursor.deinit();
    var count: usize = 0;
    var found = try cursor.first();
    while (found) : (found = try cursor.next()) count += (try cursor.readRow()).len;
    try testing.expectEqual(4, count);
}

const failure_source: Fixture.TableSource = .{
    .sql = "CREATE TABLE t(a, b TEXT DEFAULT 1.5)",
    .node = .{ .rows = &.{ "\x02\x09", "\x02\x08" } },
};

test "database: failed reads and running out of memory are reported without a leak" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{failure_source});
    defer fixture.deinit();
    try testing.checkAllAllocationFailures(testing.allocator, readEverything, .{fixture.file});
    // Each of these reads fails once: the header, page 1, the header when choosing the table, the
    // header when creating the cursor, and page 2.
    for (1..7) |n| {
        var fault: FaultStorage = .init(testing.allocator, .{ .n = n, .options = .{ .op = .read } });
        const file = try fault.wrap(try fixture.mem.open());
        defer file.close();
        const result = readEverything(testing.allocator, file);
        if (n < 6) try testing.expectError(error.InputOutput, result) else try result;
    }
}

test "database: reading never writes to the file" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{failure_source});
    defer fixture.deinit();
    for ([_]FaultStorage.Op{ .write, .sync, .truncate, .delete }) |op| {
        var fault: FaultStorage = .init(testing.allocator, .{ .n = 1, .options = .{ .op = op, .mode = .persistent } });
        const file = try fault.wrap(try fixture.mem.open());
        defer file.close();
        try readEverything(testing.allocator, file);
        try testing.expectEqual(0, fault.count);
    }
}

/// Adds 1 to the 4-byte number at `offset` in the header of `file`.
fn bumpHeader(file: Storage, offset: u64) !void {
    var bytes: [4]u8 = undefined;
    try testing.expectEqual(bytes.len, try file.readAt(&bytes, offset));
    std.mem.writeInt(u32, &bytes, std.mem.readInt(u32, &bytes, .big) + 1, .big);
    try file.writeAt(&bytes, offset);
}

const change_counter_offset = 24;
const schema_cookie_offset = 40;

test "database: a new cursor sees rows changed after the last cursor was closed" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{.{ .sql = "CREATE TABLE t(a)", .node = .{ .rows = &.{"\x02\x08"} } }});
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    const table = try db.table("t");
    // The second round checks that the file is read without using the pages kept in the cache.
    for ([_][]const []const u8{ &.{"\x02\x08"}, &.{ "\x02\x09", "\x02\x08" } }, 0..) |rows, round| {
        if (round > 0) {
            var bytes: [tree_fixture.test_page_size]u8 = @splat(0);
            tree_fixture.writeNode(&bytes, 0, .{ .rows = rows });
            try fixture.file.writeAt(&bytes, bytes.len);
            try bumpHeader(fixture.file, change_counter_offset);
        }
        var cursor = try table.cursor();
        defer cursor.deinit();
        var count: usize = 0;
        var found = try cursor.first();
        while (found) : (found = try cursor.next()) {
            const expected: i64 = if (std.mem.eql(u8, rows[count], "\x02\x09")) 1 else 0;
            try testing.expectEqualDeep(&[_]Value{.{ .integer = expected }}, try cursor.readRow());
            count += 1;
        }
        try testing.expectEqual(rows.len, count);
    }
}

test "database: a cursor is refused after the tables changed, and other failures to look do not last" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{failure_source});
    defer fixture.deinit();
    // After one read of the header, one of page 1, and one of the header when choosing the table,
    // the read when creating the cursor fails.
    var fault: FaultStorage = .init(testing.allocator, .{ .n = 4, .options = .{ .op = .read } });
    const file = try fault.wrap(try fixture.mem.open());
    defer file.close();
    const db: *Database = try .open(testing.allocator, file, .{});
    defer db.close();
    const table = try db.table("t");
    try testing.expectError(error.InputOutput, table.cursor());
    {
        var cursor = try table.cursor();
        defer cursor.deinit();
        try testing.expect(try cursor.first());
    }
    try bumpHeader(fixture.file, schema_cookie_offset);
    for (0..2) |_| try testing.expectError(error.SchemaChanged, table.cursor());
    try fixture.file.truncate(0);
    try testing.expectError(error.SchemaChanged, table.cursor());
}

/// Copies `source` to `target`, making the length the same too.
fn copyFile(source: Storage, target: Storage) !void {
    const bytes = try testing.allocator.alloc(u8, @intCast(try source.size()));
    defer testing.allocator.free(bytes);
    try testing.expectEqual(bytes.len, try source.readAt(bytes, 0));
    try target.truncate(bytes.len);
    try target.writeAt(bytes, 0);
}

/// Checks the names in the list. `expected` is those one-letter names joined in order.
fn expectNames(expected: []const u8, entries: []const Entry) !void {
    try testing.expectEqual(expected.len, entries.len);
    for (expected, entries) |name, entry| try testing.expectEqualStrings(&.{name}, entry.name);
}

const one_table = [_]Fixture.TableSource{.{ .sql = "CREATE TABLE t(a)", .node = .{ .rows = &.{"\x02\x08"} } }};
const two_tables = [_]Fixture.TableSource{
    .{ .sql = "CREATE TABLE t(b, c)", .node = .{ .rows = &.{ "\x03\x09\x08", "\x03\x08\x09" } } },
    .{ .sql = "CREATE TABLE u(a)" },
};

test "database: the list of tables is read again after it changed, and what was given before stays usable" {
    var fixture: Fixture = undefined;
    try fixture.init(&one_table);
    defer fixture.deinit();
    var changed: Fixture = undefined;
    try changed.init(&two_tables);
    defer changed.deinit();
    try bumpHeader(changed.file, schema_cookie_offset);

    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    const old_entries = try db.entries();
    const old_table = try db.table("t");
    try testing.expectError(error.NoSuchTable, db.table("u"));
    try copyFile(changed.file, fixture.file);
    _ = try db.table("u");
    try expectNames("tu", try db.entries());

    // Until it is chosen again, the old table cannot be read, even after the list has been read
    // again.
    try testing.expectError(error.SchemaChanged, old_table.cursor());
    try expectNames("t", old_entries);
    try testing.expectEqualStrings("a", old_table.columns()[0].name);
    const table = try db.table("t");
    try testing.expectEqualStrings("b", table.columns()[0].name);
    var cursor = try table.cursor();
    defer cursor.deinit();
    // The old table is refused even while there is a cursor.
    try testing.expectError(error.SchemaChanged, old_table.cursor());
    try testing.expect(try cursor.first());
    try testing.expectEqualDeep(&[_]Value{ .{ .integer = 1 }, .{ .integer = 0 } }, try cursor.readRow());
}

test "database: a file that becomes empty loses its tables, and one that is filled gets them" {
    var filled: Fixture = undefined;
    try filled.init(&one_table);
    defer filled.deinit();
    var fixture: Fixture = undefined;
    try fixture.init(&.{});
    defer fixture.deinit();
    const db: *Database = try .open(testing.allocator, fixture.file, .{});
    defer db.close();
    for (0..2) |_| {
        for (0..2) |_| try expectNames("", try db.entries());
        try testing.expectError(error.NoSuchTable, db.table("t"));
        try copyFile(filled.file, fixture.file);
        try expectNames("t", try db.entries());
        const table = try db.table("t");
        {
            var cursor = try table.cursor();
            defer cursor.deinit();
            try testing.expect(try cursor.first());
        }
        try fixture.file.truncate(0);
        try testing.expectError(error.SchemaChanged, table.cursor());
    }
}

/// Replaces the content from `one_table` to `two_tables` while the database is open, and reads it.
/// If reading it again fails, tries once more. Checks that no old list is returned after the
/// failure, and then returns that failure.
fn readReplaced(gpa: Allocator, file: Storage, old: Storage, new: Storage) !void {
    try copyFile(old, file);
    const db: *Database = try .open(gpa, file, .{});
    defer db.close();
    try expectNames("t", try db.entries());
    try copyFile(new, file);
    if (db.entries()) |entries| return expectNames("tu", entries) else |err| {
        if (db.entries()) |entries| try expectNames("tu", entries) else |again| try testing.expectEqual(err, again);
        return err;
    }
}

test "database: a failure while the list is read again does not bring the old list back" {
    var old: Fixture = undefined;
    try old.init(&one_table);
    defer old.deinit();
    var new: Fixture = undefined;
    try new.init(&two_tables);
    defer new.deinit();
    try bumpHeader(new.file, schema_cookie_offset);
    var fixture: Fixture = undefined;
    try fixture.init(&.{});
    defer fixture.deinit();
    try testing.checkAllAllocationFailures(testing.allocator, readReplaced, .{ fixture.file, old.file, new.file });
    // Each of these reads fails once: 2 when opening, 1 of the header when getting the list, and 2
    // when reading again, of the header and page 1.
    for (1..7) |n| {
        var fault: FaultStorage = .init(testing.allocator, .{ .n = n, .options = .{ .op = .read } });
        const file = try fault.wrap(try fixture.mem.open());
        defer file.close();
        const result = readReplaced(testing.allocator, file, old.file, new.file);
        if (n < 6) try testing.expectError(error.InputOutput, result) else try result;
    }
}

fn refuseExclusive(_: *anyopaque, level: Storage.LockLevel) Storage.Error!void {
    if (level == .exclusive) return error.AccessDenied;
}

test "database: a WAL file that cannot be locked is marked, even when it cannot be opened or read again" {
    var fixture: Fixture = undefined;
    try fixture.init(&one_table);
    defer fixture.deinit();
    var file = fixture.file;
    var vtable = file.vtable.*;
    vtable.lock = refuseExclusive;
    file.vtable = &vtable;
    const schema_page_kind = header_reader.len;
    var kind: [1]u8 = undefined;
    try testing.expectEqual(1, try file.readAt(&kind, schema_page_kind));

    for ([_]u8{ 1, 2 }) |version| {
        try file.writeAt(&.{ version, version }, 18);
        var report: read_start.Report = .{ .may_race_with_wal = version == 1 };
        const db: *Database = try .open(testing.allocator, file, .{ .report = &report });
        defer db.close();
        try testing.expectEqual(version == 2, report.may_race_with_wal);
        try testing.expectEqual(version == 2, db.mayRaceWithWal());

        try file.writeAt(&.{0}, schema_page_kind);
        try bumpHeader(file, schema_cookie_offset);
        report = .{ .may_race_with_wal = version == 1 };
        try testing.expectError(error.Corrupt, Database.open(testing.allocator, file, .{ .report = &report }));
        try testing.expectEqual(version == 2, report.may_race_with_wal);
        try testing.expectError(error.Corrupt, db.entries());
        try testing.expectEqual(version == 2, db.mayRaceWithWal());
        try file.writeAt(&kind, schema_page_kind);
    }
}
