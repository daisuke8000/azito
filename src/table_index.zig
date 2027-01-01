//! Works out what the items of the indexes of a table hold, and in which order they are. A
//! `WITHOUT ROWID` table is stored as the index of its primary key, so that is one of them.
//!
//! The trees of the indexes are not read here.

const std = @import("std");
const Allocator = std.mem.Allocator;
const AutomaticIndex = @import("create_table.zig").AutomaticIndex;
const Collation = @import("compare.zig").Collation;
const ColumnNames = @import("create_table.zig").ColumnNames;
const create_index = @import("create_index.zig");
const create_table = @import("create_table.zig");
const Definition = @import("create_table.zig").Definition;
const IndexColumn = @import("create_table.zig").IndexColumn;
const testing = std.testing;

/// An index of a table.
pub const Index = struct {
    /// For the primary key of a `WITHOUT ROWID` table, the name that sqlite3 gives it. There is no row
    /// with that name in `sqlite_schema`.
    name: []const u8,
    /// What the statement lists. The items are sorted by these first. The same column can come more
    /// than once.
    key: []const IndexColumn,
    /// What the items hold after `key`: the rowid, or the primary key of a `WITHOUT ROWID` table, or,
    /// if this index is that primary key, the other columns. A column that `key` has with the same
    /// collation is not stored again, and `columns` leaves it out.
    tail: []const IndexColumn,
    /// The range is not checked if `is_usable` is false.
    root_page: u32,
    /// Whether rows can be found with this index. It is false if some rows are not in it, if it has an
    /// expression, if its order depends on a collation that is not built in, or if the root page is not
    /// in the file. The tree itself can still be broken.
    is_usable: bool,

    /// Everything that an item holds, in order. The result is owned by `arena`, which is also used for
    /// the search.
    pub fn columns(self: Index, arena: Allocator) Allocator.Error![]const IndexColumn {
        var seen: std.HashMapUnmanaged(IndexColumn, void, SameValue, std.hash_map.default_max_load_percentage) = .empty;
        for (self.key) |column| try seen.put(arena, column, {});
        var all: std.ArrayList(IndexColumn) = .empty;
        try all.appendSlice(arena, self.key);
        for (self.tail) |column| if (!seen.contains(column)) try all.append(arena, column);
        return all.items;
    }

    /// Whether an item needs only one of the two, because both are the same column with the same collation. The sort order does not count.
    pub fn isSameValue(a: IndexColumn, b: IndexColumn) bool {
        return std.meta.eql(a.source, b.source) and std.ascii.eqlIgnoreCase(a.collation, b.collation);
    }

    /// Finds a column by `isSameValue`.
    const SameValue = struct {
        /// Called by the hash map.
        pub fn hash(_: SameValue, column: IndexColumn) u64 {
            var hasher: std.hash.Wyhash = .init(0);
            std.hash.autoHash(&hasher, column.source);
            for (column.collation) |byte| hasher.update(&.{std.ascii.toLower(byte)});
            return hasher.final();
        }

        /// Called by the hash map.
        pub fn eql(_: SameValue, a: IndexColumn, b: IndexColumn) bool {
            return isSameValue(a, b);
        }
    };
};

/// What is the same for all indexes in a file.
pub const File = struct {
    /// Before schema format 4, sqlite3 ignores `DESC` in an index.
    schema_format: u32,
    page_count: u32,

    fn hasRoot(self: File, page: u32) bool {
        // Page 1 is always the root of `sqlite_schema`.
        return page >= 2 and page <= self.page_count;
    }
};

/// Collects the indexes of one table.
pub const Collector = struct {
    /// Owns what is in `indexes`.
    arena: Allocator,
    /// Needed only until the last index is added.
    scratch: Allocator,
    file: File,
    table_name: []const u8,
    definition: Definition,
    /// null for one that was added.
    automatic: []?AutomaticIndex,
    /// The `Index.tail` of an index made by `CREATE INDEX`.
    tail: []const IndexColumn,
    /// The `Index.tail` of an automatic index. sqlite3 forgets the sort order of the primary key there.
    automatic_tail: []const IndexColumn,
    /// Whether every collation in the tails is built in.
    has_known_tail: bool,
    names: ?ColumnNames = null,
    /// The indexes that were added so far.
    indexes: std.ArrayList(Index) = .empty,

    const rowid_tail = [_]IndexColumn{.{ .source = .rowid }};

    /// What the `CREATE TABLE` statement of a table says, and the row in `sqlite_schema` with it.
    pub const Table = struct {
        name: []const u8,
        root_page: u32,
        definition: Definition,
        automatic_indexes: []const AutomaticIndex,
    };

    /// The indexes will also point to what `table` points to. If the table has no rowid, its primary
    /// key is added as the first index.
    pub fn init(arena: Allocator, scratch: Allocator, file: File, table: Table) Allocator.Error!Collector {
        const automatic = try scratch.alloc(?AutomaticIndex, table.automatic_indexes.len);
        for (automatic, table.automatic_indexes) |*to, from| to.* = from;
        var self: Collector = .{
            .arena = arena,
            .scratch = scratch,
            .file = file,
            .table_name = table.name,
            .definition = table.definition,
            .automatic = automatic,
            .tail = &rowid_tail,
            .automatic_tail = &rowid_tail,
            .has_known_tail = true,
        };
        if (!table.definition.without_rowid) return self;
        for (automatic, 1..) |*slot, number| {
            const index = slot.* orelse continue;
            if (!index.is_primary_key) continue;
            slot.* = null;
            self.tail = try self.directed(index.key);
            self.automatic_tail = try self.ascending(index.key);
            self.has_known_tail = hasKnownOrder(index.key);
            try self.indexes.append(arena, .{
                .name = try std.fmt.allocPrint(arena, automatic_prefix ++ "{s}_{d}", .{ table.name, number }),
                .key = self.tail,
                .tail = try self.otherColumns(),
                .root_page = table.root_page,
                .is_usable = self.has_known_tail and file.hasRoot(table.root_page),
            });
        }
        return self;
    }

    /// Adds the index in a row of `sqlite_schema` that has no statement. Ignores it if the table has no
    /// constraint for an index with that name, or if that index was added before.
    pub fn addAutomatic(self: *Collector, name: []const u8, root_page: u32) Allocator.Error!void {
        const number = automaticNumber(self.table_name, name) orelse return;
        if (number > self.automatic.len) return;
        const slot = &self.automatic[number - 1];
        const index = slot.* orelse return;
        slot.* = null;
        try self.add(name, try self.directed(index.key), self.automatic_tail, root_page, true);
    }

    /// Adds the index that `sql` creates. Ignores it if the statement cannot be read or is for another
    /// table.
    pub fn addCreated(self: *Collector, name: []const u8, sql: []const u8, root_page: u32) Allocator.Error!void {
        const statement = try create_index.parse(self.scratch, sql) orelse return;
        if (!std.ascii.eqlIgnoreCase(statement.table_name, self.table_name)) return;
        if (self.names == null) self.names = try .init(self.scratch, self.definition.columns);
        const key = try self.arena.alloc(IndexColumn, statement.terms.len);
        for (key, statement.terms) |*column, term| {
            const found = if (term.column_name) |text| try self.names.?.find(self.scratch, text) else null;
            column.* = .{
                .source = if (found) |i| .{ .column = i } else .expression,
                .collation = if (term.collation) |text|
                    try self.arena.dupe(u8, text)
                else if (found) |i| self.definition.columns[i].collation else "BINARY",
                .is_descending = term.is_descending and self.hasDescending(),
            };
        }
        try self.add(name, key, self.tail, root_page, !statement.is_partial);
    }

    fn add(self: *Collector, name: []const u8, key: []const IndexColumn, tail: []const IndexColumn, root_page: u32, has_every_row: bool) Allocator.Error!void {
        try self.indexes.append(self.arena, .{
            .name = name,
            .key = key,
            .tail = tail,
            .root_page = root_page,
            .is_usable = has_every_row and self.has_known_tail and hasKnownOrder(key) and self.file.hasRoot(root_page),
        });
    }

    fn hasDescending(self: *const Collector) bool {
        return self.file.schema_format >= 4;
    }

    /// The sort orders that `key` has in the file.
    fn directed(self: *const Collector, key: []const IndexColumn) Allocator.Error![]const IndexColumn {
        return if (self.hasDescending()) key else self.ascending(key);
    }

    fn ascending(self: *const Collector, key: []const IndexColumn) Allocator.Error![]const IndexColumn {
        const copy = try self.arena.dupe(IndexColumn, key);
        for (copy) |*column| column.is_descending = false;
        return copy;
    }

    /// The columns that a row of a `WITHOUT ROWID` table holds after its primary key. They have no effect
    /// on the order, because no two rows have the same primary key. sqlite3 3.55 still gives them the
    /// collation of the column.
    fn otherColumns(self: *const Collector) Allocator.Error![]const IndexColumn {
        const others = self.definition.record_columns[self.definition.primary_key.len..];
        const tail = try self.arena.alloc(IndexColumn, others.len);
        for (tail, others) |*column, i| column.* = .{ .source = .{ .column = i }, .collation = self.definition.columns[i].collation };
        return tail;
    }
};

const automatic_prefix = "sqlite_autoindex_";

/// Whether the order of the items can be worked out from the values of the columns.
fn hasKnownOrder(key: []const IndexColumn) bool {
    for (key) |column| {
        if (column.source == .expression) return false;
        _ = Collation.parse(column.collation) catch return false;
    }
    return true;
}

/// The number at the end of the name of an automatic index. It counts from 1. Returns null for any other
/// name.
fn automaticNumber(table_name: []const u8, name: []const u8) ?usize {
    if (!std.ascii.startsWithIgnoreCase(name, automatic_prefix)) return null;
    const after_prefix = name[automatic_prefix.len..];
    if (!std.ascii.startsWithIgnoreCase(after_prefix, table_name)) return null;
    const end = after_prefix[table_name.len..];
    if (end.len < 2 or end[0] != '_' or end[1] == '0') return null;
    for (end[1..]) |byte| if (!std.ascii.isDigit(byte)) return null;
    return std.fmt.parseInt(usize, end[1..], 10) catch null; // Too large for any table.
}

test "table_index: only the exact name of an automatic index has a number" {
    for ([_]struct { ?usize, []const u8 }{
        .{ 1, "sqlite_autoindex_t_2_1" },
        .{ 23, "SQLITE_autoindex_T_2_23" },
        .{ null, "sqlite_autoindex_t_2" },
        .{ null, "sqlite_autoindex_t_2_" },
        .{ null, "sqlite_autoindex_t_2_0" },
        .{ null, "sqlite_autoindex_t_2_01" },
        .{ null, "sqlite_autoindex_t_2_+1" },
        .{ null, "sqlite_autoindex_t_2_1_1" },
        .{ null, "sqlite_autoindex_u_2_1" },
        .{ null, "sqlite_autoindex_t_2_99999999999999999999999" },
        .{ null, "autoindex_t_2_1" },
    }) |case| {
        errdefer std.debug.print("name: {s}\n", .{case[1]});
        try testing.expectEqual(case[0], automaticNumber("t_2", case[1]));
    }
}

/// Collects `automatic` and `created` on a table, and compares what comes out, one index per line. In a
/// line, `/` ends the key.
fn expectIndexes(expected: []const u8, file: File, sql: []const u8, automatic: []const []const u8, created: []const []const u8) !void {
    errdefer std.debug.print("sql: {s}\n", .{sql});
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsed = (try create_table.parseWithIndexes(arena, sql)).?;
    var collector: Collector = try .init(arena, arena, file, .{
        .name = "t",
        .root_page = 2,
        .definition = parsed.definition,
        .automatic_indexes = parsed.automatic_indexes.?,
    });
    for (automatic, 3..) |name, root| try collector.addAutomatic(name, @intCast(root));
    for (created, 3 + automatic.len..) |statement, root| try collector.addCreated("i", statement, @intCast(root));

    var actual: std.ArrayList(u8) = .empty;
    for (collector.indexes.items) |index| {
        try actual.print(arena, "{d} {s}:", .{ index.root_page, index.name });
        for (try index.columns(arena), 0..) |column, i| {
            if (i == index.key.len) try actual.appendSlice(arena, " /");
            switch (column.source) {
                .column => |at| try actual.print(arena, " {s}", .{parsed.definition.columns[at].name}),
                .rowid, .expression => try actual.print(arena, " <{t}>", .{column.source}),
            }
            if (!std.mem.eql(u8, column.collation, "BINARY")) try actual.print(arena, "~{s}", .{column.collation});
            if (column.is_descending) try actual.append(arena, '-');
        }
        try actual.appendSlice(arena, if (index.is_usable) "\n" else " unusable\n");
    }
    try testing.expectEqualStrings(expected, actual.items);
}

const big_file: File = .{ .schema_format = 4, .page_count = 100 };

test "table_index: the items end with the rowid or the primary key" {
    try expectIndexes(
        \\3 sqlite_autoindex_t_1: b- / <rowid>
        \\4 i: c~nocase b- / <rowid>
        \\
    , big_file, "CREATE TABLE t(a INTEGER PRIMARY KEY, b, c, UNIQUE(b DESC))", &.{"sqlite_autoindex_t_1"}, &.{"CREATE INDEX i ON t(c COLLATE nocase, b DESC)"});
    // An automatic index loses the sort order of the primary key. The same column with another
    // collation is stored again.
    try expectIndexes(
        \\2 sqlite_autoindex_t_2: b- a~nocase / c v~rtrim
        \\3 sqlite_autoindex_t_1: c / b a~nocase
        \\5 i: c / b- a~nocase
        \\6 i: b a~NOCASE
        \\7 i: a~binary / b- a~nocase
        \\
    ,
        big_file,
        "CREATE TABLE t(a COLLATE nocase, b, c UNIQUE, v COLLATE rtrim, w AS (a), PRIMARY KEY(b DESC, a)) WITHOUT ROWID",
        // The primary key has no row of its own.
        &.{ "sqlite_autoindex_t_1", "sqlite_autoindex_t_2" },
        &.{ "CREATE INDEX i ON t(c)", "CREATE INDEX i ON t(b, a COLLATE NOCASE)", "CREATE INDEX i ON t(a COLLATE binary)" },
    );
}

test "table_index: DESC counts only from schema format 4 on" {
    for ([_]struct { u32, []const u8 }{ .{ 0, "" }, .{ 1, "" }, .{ 3, "" }, .{ 4, "-" } }) |case| {
        errdefer std.debug.print("format: {d}\n", .{case[0]});
        var buffer: [200]u8 = undefined;
        const expected = try std.fmt.bufPrint(&buffer,
            \\2 sqlite_autoindex_t_1: a{0s} / b
            \\3 sqlite_autoindex_t_2: b{0s} / a
            \\4 i: b{0s} / a{0s}
            \\
        , .{case[1]});
        try expectIndexes(
            expected,
            .{ .schema_format = case[0], .page_count = 100 },
            "CREATE TABLE t(a, b, PRIMARY KEY(a DESC), UNIQUE(b DESC)) WITHOUT ROWID",
            &.{"sqlite_autoindex_t_2"},
            &.{"CREATE INDEX i ON t(b DESC)"},
        );
    }
}

test "table_index: an index that cannot find every row in a known order is not usable" {
    try expectIndexes(
        \\3 i: a / <rowid>
        \\4 i: a / <rowid> unusable
        \\5 i: a <expression> / <rowid> unusable
        \\6 i: <expression>~nocase / <rowid> unusable
        \\7 i: <expression> / <rowid> unusable
        \\8 i: a~other / <rowid> unusable
        \\9 i: b~custom / <rowid> unusable
        \\10 i: b~rtrim / <rowid>
        \\
    , big_file, "CREATE TABLE t(a, b COLLATE custom)", &.{}, &.{
        "CREATE INDEX i ON t(a)",
        "CREATE INDEX i ON t(a) WHERE a > 0",
        "CREATE INDEX i ON t(a, b + 1)",
        "CREATE INDEX i ON t((a || b) COLLATE nocase)",
        "CREATE INDEX i ON t(\"no column\")",
        "CREATE INDEX i ON t(a COLLATE other)",
        "CREATE INDEX i ON t(b)",
        "CREATE INDEX i ON t(b COLLATE rtrim)",
    });
    // Rows with equal keys are in the order of the primary key.
    try expectIndexes(
        \\2 sqlite_autoindex_t_1: a~custom / b unusable
        \\3 i: b / a~custom unusable
        \\
    , big_file, "CREATE TABLE t(a PRIMARY KEY COLLATE custom, b) WITHOUT ROWID", &.{}, &.{"CREATE INDEX i ON t(b)"});
    // The root pages are 2, 3, and 4.
    try expectIndexes(
        \\2 sqlite_autoindex_t_1: a / b
        \\3 i: b / a
        \\4 i: b / a unusable
        \\
    , .{ .schema_format = 4, .page_count = 3 }, "CREATE TABLE t(a PRIMARY KEY, b) WITHOUT ROWID", &.{}, &.{ "CREATE INDEX i ON t(b)", "CREATE INDEX i ON t(b)" });
}

test "table_index: rows that belong to no index of the table are ignored" {
    try expectIndexes(
        \\4 sqlite_autoindex_t_1: a / <rowid>
        \\
    , big_file, "CREATE TABLE t(a UNIQUE)", &.{ "i", "sqlite_autoindex_t_1", "sqlite_autoindex_t_1", "sqlite_autoindex_t_2" }, &.{
        "CREATE INDEX i ON u(a)",
        "CREATE INDEX i ON t(a",
        "",
    });
}
