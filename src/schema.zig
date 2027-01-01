//! Reads the table `sqlite_schema`, whose root is page 1, and lists what is in the database. The indexes of
//! each table are worked out from the statements.

const std = @import("std");
const Allocator = std.mem.Allocator;
const AutomaticIndex = @import("create_table.zig").AutomaticIndex;
const create_table = @import("create_table.zig");
const Cursor = @import("cursor.zig").Cursor;
const CursorError = @import("cursor.zig").Error;
const Definition = @import("create_table.zig").Definition;
const Header = @import("header.zig").Header;
const Index = @import("table_index.zig").Index;
const Pager = @import("pager.zig").Pager;
const record = @import("record.zig");
const table_index = @import("table_index.zig");
const text = @import("text.zig");
const TextEncoding = @import("header.zig").TextEncoding;
const tree_fixture = @import("tree_fixture.zig");
const testing = std.testing;

/// The root page of `sqlite_schema`.
const root_page = 1;

/// A row whose column has an unexpected type or value gives `error.Corrupt`.
pub const Error = CursorError;

/// The definition of a table. The shadow tables that a virtual table uses (such as `name_content`)
/// are returned as ordinary tables, because the name alone cannot tell them apart.
pub const Table = union(enum) {
    definition: Definition,
    /// A table made with `CREATE VIRTUAL TABLE`.
    virtual,
    /// The statement cannot be read. This is also given when there is no statement.
    unreadable,
};

/// The kind of an object.
pub const Object = union(enum) {
    table: Table,
    index,
    view,
    trigger,
};

/// One row of `sqlite_schema`.
pub const Entry = struct {
    object: Object,
    name: []const u8,
    /// For an index or trigger, the name of the table or view it belongs to. For a table or view,
    /// the same as `name`.
    table_name: []const u8,
    /// The number of the root page. It is 0 for views, triggers, and virtual tables, and a NULL in
    /// the file also becomes 0. The range is not checked.
    root_page: u32,
    /// The statement that created it. null for an index that was made automatically.
    sql: ?[]const u8,
    /// For a table, its indexes in the order they are stored. The primary key of a `WITHOUT ROWID`
    /// table is one of them, and comes first. An index whose columns cannot be worked out is left out.
    /// Empty for anything else.
    indexes: []const Index = &.{},
};

/// Call `deinit` when done with it.
pub const Schema = struct {
    /// Owns all the text in here.
    arena: std.heap.ArenaAllocator,
    /// All rows, in the order they are stored.
    entries: []const Entry,

    /// Frees all the text in here.
    pub fn deinit(self: Schema) void {
        self.arena.deinit();
    }
};

/// Reads all rows. Text is converted from the encoding of the file to UTF-8. Text that is already
/// UTF-8 is copied as it is, without checking that it is valid. `header` is the header of the file
/// of `pager`. The cache of `pager` needs room for as many pages as the tree is deep, and one more
/// page.
pub fn read(gpa: Allocator, pager: *Pager, header: Header) Error!Schema {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    var cursor: Cursor = .init(pager, header.usableSize(), root_page);
    defer cursor.deinit();

    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var entries: std.ArrayList(Entry) = .empty;
    var automatic: std.ArrayList(?[]const AutomaticIndex) = .empty;
    var found = try cursor.first();
    while (found) : (found = try cursor.next()) {
        const content = try cursor.readContent(gpa);
        defer content.deinit(gpa);
        const row = try readRow(arena.allocator(), content.bytes, header.text_encoding orelse .utf8);
        try entries.append(arena.allocator(), row.entry);
        try automatic.append(scratch.allocator(), row.automatic_indexes);
    }
    const all = try entries.toOwnedSlice(arena.allocator());
    const file: table_index.File = .{ .schema_format = header.schema_format, .page_count = pager.page_count };
    try attachIndexes(arena.allocator(), scratch.allocator(), file, all, automatic.items);
    return .{ .arena = arena, .entries = all };
}

/// Fills in `Entry.indexes`. `automatic` has `Parsed.automatic_indexes` for each table, and null for
/// anything else. Time and memory stay proportional to the size of the rows, even if the file is broken.
fn attachIndexes(
    arena: Allocator,
    scratch: Allocator,
    file: table_index.File,
    entries: []Entry,
    automatic: []const ?[]const AutomaticIndex,
) Allocator.Error!void {
    // null for anything but a table whose indexes can be worked out.
    const collectors = try scratch.alloc(?table_index.Collector, entries.len);
    // The keys are in lower case.
    var tables: std.StringHashMapUnmanaged(usize) = .empty;
    for (collectors, entries, automatic, 0..) |*collector, entry, automatic_indexes, i| {
        collector.* = null;
        if (entry.object != .table) continue;
        const position = try tables.getOrPut(scratch, try std.ascii.allocLowerString(scratch, entry.name));
        // `Database.table` chooses the first one too.
        if (position.found_existing) continue;
        position.value_ptr.* = i;
        collector.* = try .init(arena, scratch, file, .{
            .name = entry.name,
            .root_page = entry.root_page,
            .definition = switch (entry.object.table) {
                .definition => |definition| definition,
                .virtual, .unreadable => continue,
            },
            .automatic_indexes = automatic_indexes orelse continue,
        });
    }
    for (entries) |entry| {
        if (entry.object != .index) continue;
        const position = tables.get(try std.ascii.allocLowerString(scratch, entry.table_name)) orelse continue;
        const collector = if (collectors[position]) |*collector| collector else continue;
        const sql = entry.sql orelse "";
        // As in sqlite3, an empty statement is the same as none.
        if (sql.len == 0) try collector.addAutomatic(entry.name, entry.root_page) else try collector.addCreated(entry.name, sql, entry.root_page);
    }
    for (entries, collectors) |*entry, *collector| {
        if (collector.*) |*filled| entry.indexes = try filled.indexes.toOwnedSlice(arena);
    }
}

/// One row, before the indexes are known.
const Row = struct {
    entry: Entry,
    /// `Parsed.automatic_indexes` of a table. null for anything else.
    automatic_indexes: ?[]const AutomaticIndex,
};

fn readRow(arena: Allocator, payload: []const u8, encoding: TextEncoding) (Allocator.Error || record.Error)!Row {
    var reader: record.Reader = try .init(payload);
    const kind = std.meta.stringToEnum(std.meta.Tag(Object), try readText(arena, &reader, encoding) orelse return error.Corrupt) orelse
        return error.Corrupt;
    const name = try readText(arena, &reader, encoding) orelse return error.Corrupt;
    const table_name = try readText(arena, &reader, encoding) orelse return error.Corrupt;
    const page: ?u32 = switch (try reader.next() orelse .null) {
        .integer => |integer| std.math.cast(u32, integer) orelse return error.Corrupt,
        .null => null,
        .real, .text, .blob => return error.Corrupt,
    };
    const sql = try readText(arena, &reader, encoding);
    const is_virtual = kind == .table and create_table.isVirtual(sql orelse "");
    // For things without a root, NULL is valid as well as 0.
    const may_lack_root = switch (kind) {
        .table => is_virtual,
        .index => false,
        .view, .trigger => true,
    };
    const parsed = if (kind == .table and !is_virtual) try create_table.parseWithIndexes(arena, sql orelse "") else null;
    return .{
        .entry = .{
            .object = switch (kind) {
                .table => .{ .table = if (is_virtual) .virtual else if (parsed) |table| .{ .definition = table.definition } else .unreadable },
                .index => .index,
                .view => .view,
                .trigger => .trigger,
            },
            .name = name,
            .table_name = table_name,
            .root_page = page orelse if (may_lack_root) 0 else return error.Corrupt,
            .sql = sql,
        },
        .automatic_indexes = if (parsed) |table| table.automatic_indexes else null,
    };
}

/// Returns the next value as UTF-8. Returns null if it is NULL or there are no more values.
fn readText(arena: Allocator, reader: *record.Reader, encoding: TextEncoding) (Allocator.Error || record.Error)!?[]const u8 {
    const bytes = switch (try reader.next() orelse .null) {
        .null => return null,
        .text => |bytes| bytes,
        .integer, .real, .blob => return error.Corrupt,
    };
    return try text.toUtf8(arena, bytes, encoding);
}

fn testHeader(encoding: ?TextEncoding) Header {
    var header = std.mem.zeroes(Header);
    header.page_size = tree_fixture.test_page_size;
    header.reserved = tree_fixture.test_page_size - tree_fixture.test_usable_size;
    header.text_encoding = encoding;
    return header;
}

/// The content of a row made of the given values. Integers are always written in 8 bytes.
fn testRow(comptime values: []const record.Value) []const u8 {
    return comptime blk: {
        var types: []const u8 = "";
        var body: []const u8 = "";
        for (values) |value| {
            const serial_type, const bytes: []const u8 = switch (value) {
                .null => .{ 0, "" },
                .integer => |integer| .{ 6, &std.mem.toBytes(std.mem.nativeToBig(i64, integer)) },
                .real => unreachable, // Not used.
                .text => |bytes| .{ 13 + 2 * bytes.len, bytes },
                .blob => |bytes| .{ 12 + 2 * bytes.len, bytes },
            };
            types = types ++ [_]u8{@as(u7, serial_type)};
            body = body ++ bytes;
        }
        break :blk [_]u8{@as(u7, types.len + 1)} ++ types ++ body;
    };
}

const table_row = testRow(&.{ .{ .text = "table" }, .{ .text = "t1" }, .{ .text = "t1" }, .{ .integer = 2 }, .{ .text = "CREATE TABLE t1(a INT)" } });
const broken_row = testRow(&.{ .{ .text = "table" }, .{ .text = "t2" }, .{ .text = "t2" }, .{ .integer = 3 }, .{ .text = "CREATE TABLE t2(a\"" } });
const index_row = testRow(&.{ .{ .text = "index" }, .{ .text = "i1" }, .{ .text = "t1" }, .{ .integer = 4 }, .null });
const view_row = testRow(&.{ .{ .text = "view" }, .{ .text = "v" }, .{ .text = "v" }, .{ .integer = 0 }, .{ .text = "CREATE VIEW v AS 1" } });
const trigger_row = testRow(&.{ .{ .text = "trigger" }, .{ .text = "g" }, .{ .text = "t1" }, .{ .integer = 0 }, .{ .text = "x" } });

test "schema: every kind of row is read in order and a broken statement is only marked" {
    var fixture: tree_fixture.Fixture = undefined;
    try fixture.init(&.{}, .{ .first_page = .{ .rows = &.{ table_row, index_row, broken_row, view_row, trigger_row } } });
    defer fixture.deinit();
    for ([_]?TextEncoding{ .utf8, null }) |encoding| {
        const schema = try read(testing.allocator, &fixture.pager, testHeader(encoding));
        defer schema.deinit();
        try testing.expectEqualDeep(&[_]Entry{
            .{
                .object = .{ .table = .{ .definition = .{
                    .columns = &.{.{ .name = "a", .declared_type = "INT", .affinity = .integer }},
                    .primary_key = &.{},
                    .rowid_alias = null,
                    .record_columns = &.{0},
                    .without_rowid = false,
                    .autoincrement = false,
                    .strict = false,
                    .has_check = false,
                    .has_foreign_key = false,
                } } },
                .name = "t1",
                .table_name = "t1",
                .root_page = 2,
                .sql = "CREATE TABLE t1(a INT)",
            },
            .{ .object = .index, .name = "i1", .table_name = "t1", .root_page = 4, .sql = null },
            .{ .object = .{ .table = .unreadable }, .name = "t2", .table_name = "t2", .root_page = 3, .sql = "CREATE TABLE t2(a\"" },
            .{ .object = .view, .name = "v", .table_name = "v", .root_page = 0, .sql = "CREATE VIEW v AS 1" },
            .{ .object = .trigger, .name = "g", .table_name = "t1", .root_page = 0, .sql = "x" },
        }, schema.entries);
        try testing.expectEqual(0, fixture.borrowed());
    }
}

test "schema: a table has the indexes that name it, and only those" {
    const row = struct {
        fn row(comptime kind: []const u8, comptime name: []const u8, comptime table: []const u8, comptime root: i64, comptime sql: record.Value) []const u8 {
            return testRow(&.{ .{ .text = kind }, .{ .text = name }, .{ .text = table }, .{ .integer = root }, sql });
        }
    }.row;
    var fixture: tree_fixture.Fixture = undefined;
    // Each row is shorter than 100 bytes, and together they fit in one page.
    try fixture.init(&.{ .{ .leaf = &.{} }, .{ .leaf = &.{} } }, .{ .first_page = .{ .rows = &.{
        row("table", "T", "T", 2, .{ .text = "CREATE TABLE T(a UNIQUE,b)" }),
        row("index", "sqlite_autoindex_T_1", "T", 3, .null),
        row("index", "sqlite_autoindex_T_2", "T", 3, .null),
        row("index", "i", "t", 4, .{ .text = "CREATE INDEX i ON t(b DESC)" }),
        row("index", "j", "u", 3, .{ .text = "CREATE INDEX j ON u(b)" }),
    } } });
    defer fixture.deinit();
    var header = testHeader(.utf8);
    header.schema_format = 4;
    const schema = try read(testing.allocator, &fixture.pager, header);
    defer schema.deinit();
    const tail: []const create_table.IndexColumn = &.{.{ .source = .rowid }};
    try testing.expectEqualDeep(&[_]Index{
        .{ .name = "sqlite_autoindex_T_1", .key = &.{.{ .source = .{ .column = 0 } }}, .tail = tail, .root_page = 3, .is_usable = true },
        // The file has only 3 pages.
        .{ .name = "i", .key = &.{.{ .source = .{ .column = 1 }, .is_descending = true }}, .tail = tail, .root_page = 4, .is_usable = false },
    }, schema.entries[0].indexes);
    for (schema.entries[1..]) |entry| try testing.expectEqual(0, entry.indexes.len);
}

test "schema: a file without tables has no rows" {
    var fixture: tree_fixture.Fixture = undefined;
    try fixture.init(&.{}, .{ .first_page = .{ .rows = &.{} } });
    defer fixture.deinit();
    const schema = try read(testing.allocator, &fixture.pager, testHeader(null));
    defer schema.deinit();
    try testing.expectEqual(0, schema.entries.len);
}

test "schema: UTF-16 text becomes UTF-8" {
    const little = testRow(&.{ .{ .text = "t\x00a\x00b\x00l\x00e\x00" }, .{ .text = "\x17\x52" }, .{ .text = "\x17\x52" }, .{ .integer = 0 }, .{ .text = "a\x00" } });
    const big = testRow(&.{ .{ .text = "\x00t\x00a\x00b\x00l\x00e" }, .{ .text = "\x52\x17" }, .{ .text = "\x52\x17" }, .{ .integer = 0 }, .{ .text = "\x00a" } });
    for ([_]struct { TextEncoding, []const u8 }{ .{ .utf16le, little }, .{ .utf16be, big } }) |case| {
        errdefer std.debug.print("{t}\n", .{case[0]});
        var fixture: tree_fixture.Fixture = undefined;
        try fixture.init(&.{}, .{ .first_page = .{ .rows = &.{case[1]} } });
        defer fixture.deinit();
        const schema = try read(testing.allocator, &fixture.pager, testHeader(case[0]));
        defer schema.deinit();
        try testing.expectEqualDeep(&[_]Entry{
            .{ .object = .{ .table = .unreadable }, .name = "列", .table_name = "列", .root_page = 0, .sql = "a" },
        }, schema.entries);
    }
}

test "schema: a view, a trigger and a virtual table may have NULL as the root page" {
    const virtual_sql = "CREATE VIRTUAL TABLE n USING m(a)";
    const view_sql = "CREATE VIEW v AS SELECT 1";
    var fixture: tree_fixture.Fixture = undefined;
    try fixture.init(&.{}, .{ .first_page = .{ .rows = &.{
        testRow(&.{ .{ .text = "view" }, .{ .text = "v" }, .{ .text = "v" }, .null, .{ .text = view_sql } }),
        testRow(&.{ .{ .text = "trigger" }, .{ .text = "g" }, .{ .text = "t1" }, .null, .{ .text = "x" } }),
        testRow(&.{ .{ .text = "table" }, .{ .text = "n" }, .{ .text = "n" }, .null, .{ .text = virtual_sql } }),
        table_row,
    } } });
    defer fixture.deinit();
    const schema = try read(testing.allocator, &fixture.pager, testHeader(.utf8));
    defer schema.deinit();
    try testing.expectEqualDeep(&[_]Entry{
        .{ .object = .view, .name = "v", .table_name = "v", .root_page = 0, .sql = view_sql },
        .{ .object = .trigger, .name = "g", .table_name = "t1", .root_page = 0, .sql = "x" },
        .{ .object = .{ .table = .virtual }, .name = "n", .table_name = "n", .root_page = 0, .sql = virtual_sql },
    }, schema.entries[0..3]);
    try testing.expectEqual(1, schema.entries[3].object.table.definition.columns.len);
}

test "schema: rows that break the rules are corrupt" {
    const table: record.Value = .{ .text = "table" };
    const name: record.Value = .{ .text = "t1" };
    for ([_][]const u8{
        "", // No header.
        testRow(&.{}),
        testRow(&.{ table, name, name }),
        testRow(&.{ table, name, name, .null, .null }),
        testRow(&.{ table, name, name, .null, .{ .text = "CREATE TABLE t1(a)" } }),
        testRow(&.{ .{ .text = "index" }, name, name, .null, .null }),
        testRow(&.{ table, name, name, .{ .text = "12" }, .null }),
        testRow(&.{ table, name, name, .{ .integer = -1 }, .null }),
        testRow(&.{ table, name, name, .{ .integer = 1 << 32 }, .null }),
        testRow(&.{ table, name, name, .{ .integer = 2 }, .{ .integer = 0 } }),
        testRow(&.{ table, name, .null, .{ .integer = 2 }, .null }),
        testRow(&.{ table, .null, name, .{ .integer = 2 }, .null }),
        testRow(&.{ table, .{ .blob = "t1" }, name, .{ .integer = 2 }, .null }),
        testRow(&.{ .{ .text = "Table" }, name, name, .{ .integer = 2 }, .null }),
        table_row[0 .. table_row.len - 1],
    }) |row| {
        errdefer std.debug.print("row: {x}\n", .{row});
        var fixture: tree_fixture.Fixture = undefined;
        try fixture.init(&.{}, .{ .first_page = .{ .rows = &.{ index_row, row } } });
        defer fixture.deinit();
        try testing.expectError(error.Corrupt, read(testing.allocator, &fixture.pager, testHeader(.utf8)));
        try testing.expectEqual(0, fixture.borrowed());
    }
}

test "schema: rows that share bytes do not make a list larger than the file" {
    // A number of rows whose total is no larger than the content of a one-page file, and one whose
    // total is.
    const fitting = tree_fixture.test_page_size / table_row.len;
    for ([_]u8{ fitting, fitting + 1 }) |count| {
        errdefer std.debug.print("rows {d}\n", .{count});
        var fixture: tree_fixture.Fixture = undefined;
        try fixture.init(&.{}, .{ .first_page = .{ .rows = &.{table_row} } });
        defer fixture.deinit();
        // Every cell pointer points to the same single row.
        var pointer: [2]u8 = undefined;
        try testing.expectEqual(2, try fixture.file.readAt(&pointer, 108));
        try fixture.file.writeAt(&.{count}, 104);
        for (0..count) |i| try fixture.file.writeAt(&pointer, 108 + i * 2);
        if (read(testing.allocator, &fixture.pager, testHeader(.utf8))) |schema| {
            defer schema.deinit();
            try testing.expectEqual(fitting, schema.entries.len);
        } else |err| {
            try testing.expectEqual(error.Corrupt, err);
            try testing.expectEqual(fitting + 1, count);
        }
        try testing.expectEqual(0, fixture.borrowed());
    }
}

test "schema: failed reads and running out of memory are reported" {
    var fixture: tree_fixture.Fixture = undefined;
    try fixture.init(&.{}, .{ .first_page = .{ .rows = &.{ table_row, index_row } }, .fail_read = 1 });
    defer fixture.deinit();
    try testing.expectError(error.InputOutput, read(testing.allocator, &fixture.pager, testHeader(.utf8)));
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator, pager: *Pager) !void {
            const schema = try read(gpa, pager, testHeader(.utf8));
            schema.deinit();
        }
    }.run, .{&fixture.pager});
}
