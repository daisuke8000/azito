//! Makes databases with varied settings and contents from a seed number, for testing the parts that read files.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Sqlite3 = @import("sqlite3.zig").Sqlite3;
const Workspace = @import("workspace.zig").Workspace;

pub const page_sizes = [_]u32{ 512, 1024, 4096, 8192, 65536 };

pub const Encoding = enum {
    utf8,
    utf16le,
    utf16be,

    fn pragma(self: Encoding) []const u8 {
        return switch (self) {
            .utf8 => "UTF-8",
            .utf16le => "UTF-16le",
            .utf16be => "UTF-16be",
        };
    }
};

/// The numbers are the values of `PRAGMA auto_vacuum`.
pub const AutoVacuum = enum(u2) { none = 0, full = 1, incremental = 2 };

/// How many bytes to leave free at the end of each page. null is the default of sqlite3, which depends on the version, so `create` finds it out.
pub const reserves = [_]?u8{ null, 13, 32 };

pub const Config = struct {
    page_size: u32,
    encoding: Encoding,
    auto_vacuum: AutoVacuum,
    reserve: ?u8,

    /// Any 135 seeds in a row use every combination once.
    pub fn fromSeed(seed: u64) Config {
        // 5 and 27 share no factor, so the page size cycles independently of the other three.
        return .{
            .page_size = page_sizes[@intCast(seed % 5)],
            .encoding = @fromBackingInt(@as(u2, @intCast(seed % 3))),
            .auto_vacuum = @fromBackingInt(@as(u2, @intCast(seed / 3 % 3))),
            .reserve = reserves[@intCast(seed / 9 % 3)],
        };
    }
};

/// Page shapes that are easy to read or write wrongly. Each one gets a table with the same name as its `tag`.
pub const Shape = enum {
    /// A table tree at least three pages deep.
    deep_table,
    /// An index tree at least three pages deep.
    deep_index,
    /// A chain of at least three overflow pages.
    overflow_chain,
    /// Pages with free space between the cells, left by deleted rows.
    deleted_rows,
    /// A freelist that is split over two or more trunk pages.
    split_freelist,

    // Around X, the largest payload that fits on the page as a whole.
    table_max_below,
    table_max_equal,
    table_max_above,
    index_max_below,
    index_max_equal,
    index_max_above,

    // Around the payload size at which K, the part that stays on the page after an overflow, is exactly X. One byte more, and the part that stays drops to M.
    table_spill_below,
    table_spill_equal,
    table_spill_above,
    index_spill_below,
    index_spill_equal,
    index_spill_above,

    /// Returns the edge, if this is a shape for an edge size.
    pub fn edge(self: Shape) ?Edge {
        return switch (self) {
            .deep_table, .deep_index, .overflow_chain, .deleted_rows, .split_freelist => null,
            .table_max_below => .{ .tree = .table, .kind = .max, .offset = -1 },
            .table_max_equal => .{ .tree = .table, .kind = .max, .offset = 0 },
            .table_max_above => .{ .tree = .table, .kind = .max, .offset = 1 },
            .index_max_below => .{ .tree = .index, .kind = .max, .offset = -1 },
            .index_max_equal => .{ .tree = .index, .kind = .max, .offset = 0 },
            .index_max_above => .{ .tree = .index, .kind = .max, .offset = 1 },
            .table_spill_below => .{ .tree = .table, .kind = .spill, .offset = -1 },
            .table_spill_equal => .{ .tree = .table, .kind = .spill, .offset = 0 },
            .table_spill_above => .{ .tree = .table, .kind = .spill, .offset = 1 },
            .index_spill_below => .{ .tree = .index, .kind = .spill, .offset = -1 },
            .index_spill_equal => .{ .tree = .index, .kind = .spill, .offset = 0 },
            .index_spill_above => .{ .tree = .index, .kind = .spill, .offset = 1 },
        };
    }

    /// Whether to make this shape with these settings. With large pages, a deep table tree and a split freelist take several MB, so they are made only with small pages.
    pub fn fits(self: Shape, config: Config) bool {
        return switch (self) {
            .deep_table => config.page_size <= 1024,
            // full removes free pages from the file at every commit.
            .split_freelist => config.page_size <= 1024 and config.auto_vacuum != .full,
            else => true,
        };
    }

    /// The name in `dbstat` of the tree that has the shape.
    pub fn treeName(self: Shape) []const u8 {
        const on_index = if (self.edge()) |e| e.tree == .index else self == .deep_index;
        return switch (self) {
            inline else => |tag| if (on_index) @tagName(tag) ++ index_suffix else @tagName(tag),
        };
    }
};

const index_suffix = "_v";

pub const Shapes = std.EnumSet(Shape);

/// Ways to make a table that are easy to read or write wrongly. They are made with every setting.
/// Each one except `many_tables` gets one table with the same name as its `tag`.
pub const TableForm = enum {
    /// A table that got columns from `ALTER TABLE ADD COLUMN` with a default after it already had rows. The old rows do not store the added columns.
    added_column,
    /// A `WITHOUT ROWID` table with a second index besides the tree of its primary key.
    without_rowid_index,
    /// An `AUTOINCREMENT` table whose last rows are deleted, so that only `sqlite_sequence` still has the largest rowid that was used.
    autoincrement_rowid,
    /// More than 30 tables.
    many_tables,
};

pub const TableForms = std.EnumSet(TableForm);

/// Which shapes and forms to make. The default is all of them.
pub const Parts = struct {
    shapes: Shapes = .full,
    forms: TableForms = .full,
};

pub const Tree = enum { table, index };

pub const Edge = struct {
    tree: Tree,
    kind: enum { max, spill },
    offset: i2,

    /// The payload size at this edge.
    pub fn payload(self: Edge, usable: u32) u32 {
        const max = maxLocal(self.tree, usable);
        const base = switch (self.kind) {
            .max => max,
            // One overflow page is exactly full, and the other X bytes stay on the page.
            .spill => max + usable - 4,
        };
        return @intCast(@as(i64, base) + self.offset);
    }
};

/// X, the largest payload that fits on the page as a whole. `usable` is U, the page size minus the reserved bytes.
pub fn maxLocal(tree: Tree, usable: u32) u32 {
    return switch (tree) {
        .table => usable - 35,
        .index => (usable - 12) * 64 / 255 - 23,
    };
}

/// How much of a payload of `payload` bytes is on the leaf page. The rest goes to overflow pages.
pub fn localSize(tree: Tree, usable: u32, payload: u32) u32 {
    const max = maxLocal(tree, usable);
    if (payload <= max) return payload;
    const min = (usable - 12) * 32 / 255 - 23;
    const kept = min + (payload - min) % (usable - 4);
    return if (kept <= max) kept else min;
}

pub const Script = struct {
    config: Config,
    /// The names of the tables that hold varied values. They all have a rowid. The tables made for shapes and forms are not in here.
    tables: []const []const u8,
    /// The statements to run on an empty database. They include dot-commands of sqlite3, so read them with `.read`.
    sql: []const u8,
};

/// The same `seed` always gives the same result, which `arena` owns. Takes the default number of reserved bytes to be 0.
pub fn generate(arena: Allocator, seed: u64) Allocator.Error!Script {
    return generateParts(arena, seed, .{}, 0);
}

/// Like `generate`, but makes only what is in `parts`.
/// `default_reserve` is how many bytes the sqlite3 that will run the script reserves by default. The edges use it for seeds that do not set the reserve.
pub fn generateParts(arena: Allocator, seed: u64, parts: Parts, default_reserve: u8) Allocator.Error!Script {
    const config: Config = .fromSeed(seed);
    var prng: std.Random.DefaultPrng = .init(seed);
    var builder: Builder = .{ .arena = arena, .random = prng.random() };

    try builder.settings(config);
    try builder.print("BEGIN;\n", .{});
    const tables = try arena.alloc([]const u8, 1 + builder.below(3));
    for (tables, 1..) |*name, number| {
        name.* = try std.fmt.allocPrint(arena, "t{d}", .{number});
        try builder.table(name.*);
    }
    const usable = config.page_size - (config.reserve orelse default_reserve);
    for (std.enums.values(Shape)) |shape| {
        if (parts.shapes.contains(shape) and shape.fits(config)) try builder.shape(shape, usable);
    }
    // This continues the random sequence, so it comes after the page shapes and leaves their contents unchanged.
    for (std.enums.values(TableForm)) |form| {
        if (parts.forms.contains(form)) try builder.tableForm(form);
    }
    // Delete these rows last, so that no later table uses the freed pages.
    if (parts.shapes.contains(.split_freelist) and Shape.split_freelist.fits(config)) {
        try builder.print("DELETE FROM {t};\n", .{Shape.split_freelist});
    }
    try builder.print("COMMIT;\n", .{});
    return .{ .config = config, .tables = tables, .sql = builder.out.items };
}

/// Runs the SQL of `seed` in sqlite3 to make a new database `<seed>.db` in `workspace`.
/// If sqlite3 fails, writes its message to `log`.
pub fn create(arena: Allocator, workspace: Workspace, sqlite3: Sqlite3, seed: u64, log: *Io.Writer) !Created {
    return createParts(arena, workspace, sqlite3, seed, .{}, log);
}

pub const Created = struct { script: Script, database: []const u8 };

/// Like `create`, but makes only the shapes in `shapes`.
pub fn createShapes(arena: Allocator, workspace: Workspace, sqlite3: Sqlite3, seed: u64, shapes: Shapes, log: *Io.Writer) !Created {
    return createParts(arena, workspace, sqlite3, seed, .{ .shapes = shapes }, log);
}

/// Like `create`, but makes only what is in `parts`.
pub fn createParts(arena: Allocator, workspace: Workspace, sqlite3: Sqlite3, seed: u64, parts: Parts, log: *Io.Writer) !Created {
    const config: Config = .fromSeed(seed);
    const default_reserve = if (config.reserve == null) try readDefaultReserve(arena, workspace, sqlite3, config, log) else 0;
    const script = try generateParts(arena, seed, parts, default_reserve);
    const database = try std.fmt.allocPrint(arena, "{d}.db", .{seed});
    try runScript(arena, workspace, sqlite3, database, try std.fmt.allocPrint(arena, "{d}.sql", .{seed}), script.sql, log);
    return .{ .script = script, .database = database };
}

/// How many bytes sqlite3 reserves with these settings when it is not told. Makes a small file and reads the number from its header.
fn readDefaultReserve(arena: Allocator, workspace: Workspace, sqlite3: Sqlite3, config: Config, log: *Io.Writer) !u8 {
    var builder: Builder = .{ .arena = arena, .random = undefined }; // No random numbers are used.
    try builder.settings(config);
    try builder.print("CREATE TABLE t(v);\n", .{});
    const database = "default-reserve.db";
    try runScript(arena, workspace, sqlite3, database, "default-reserve.sql", builder.out.items, log);

    var buffer: [100]u8 = undefined;
    const header = try workspace.dir.readFile(workspace.io, database, &buffer);
    if (header.len < buffer.len) return error.InvalidDatabase;
    const reserve = header[20];
    // Let the next seed start from a new file too.
    try workspace.dir.deleteFile(workspace.io, database);
    return reserve;
}

/// Writes `sql` to `script_name`, and has sqlite3 open `database` and run it.
fn runScript(arena: Allocator, workspace: Workspace, sqlite3: Sqlite3, database: []const u8, script_name: []const u8, sql: []const u8, log: *Io.Writer) !void {
    try workspace.dir.writeFile(workspace.io, .{ .sub_path = script_name, .data = sql });
    const read = try std.fmt.allocPrint(arena, ".read {s}", .{script_name});
    const result = try sqlite3.run(workspace, database, &.{read}, .{});
    defer result.deinit(workspace.gpa);
    // The exit code does not always show that a dot-command failed.
    if (!result.term.success() or result.stderr.len > 0) {
        try log.print("sqlite3 failed on {s} ({f}): {s}\n", .{ database, result.term, result.stderr });
        return error.Sqlite3Failed;
    }
}

/// The range of integers stored in each number of bytes, as absolute values. A negative number counts as `-1 - value`, so that it uses the same range.
pub const IntegerWidth = struct {
    bytes: u8,
    low: i64,
    high: i64,

    pub fn contains(self: IntegerWidth, value: i64) bool {
        const magnitude = if (value < 0) ~value else value;
        return self.low <= magnitude and magnitude <= self.high;
    }
};

/// A record can store 0 and 1 in its header alone, with no bytes of content. Here they count as 1 byte.
pub const integer_widths = blk: {
    var widths: [6]IntegerWidth = undefined;
    var low: i64 = 0;
    for (&widths, [_]u8{ 1, 2, 3, 4, 6, 8 }) |*width, bytes| {
        const high: i64 = std.math.maxInt(i64) >> (64 - 8 * @as(u7, bytes));
        width.* = .{ .bytes = bytes, .low = low, .high = high };
        low = high +% 1;
    }
    break :blk widths;
};

/// Both ends of every width, positive and negative.
const edge_integers = blk: {
    var values: [integer_widths.len * 4]i64 = undefined;
    for (integer_widths, 0..) |width, i| {
        values[i * 4 ..][0..4].* = .{ width.low, width.high, ~width.low, ~width.high };
    }
    break :blk values;
};

/// Values that go into every table.
const edge_values = blk: {
    @setEvalBranchQuota(20_000);
    var values: [edge_integers.len][]const u8 = undefined;
    for (&values, edge_integers) |*value, integer| value.* = std.fmt.comptimePrint("{d}", .{integer});
    break :blk values ++ [_][]const u8{
        "1",
        "NULL",
        "''",
        "x''",
        "0.0",
        "1.0",
        "-0.1",
        "1.7976931348623157e308",
        "2.2250738585072014e-308",
        "5e-324",
        "9e999",
        "-9e999",
        // Values with many digits that could be integers or reals.
        "9007199254740992.0",
    };
};

/// Rowids that go into every table.
const edge_rowids = [_]i64{ std.math.minInt(i64), -1, 0, 1, std.math.maxInt(i64) };

/// The empty string is a column without a type.
const column_types = [_][]const u8{ "", " INTEGER", " TEXT", " BLOB", " REAL", " NUMERIC" };

/// Defaults for the columns added with `ALTER TABLE ADD COLUMN`. NULL is not one of them, because it is hard to tell from a row that lacks the column.
const added_defaults = [_][]const u8{ "0", "1", "-5", "9223372036854775807", "1.5", "''", "'既定 😀'", "x''", "x'00ff'" };

/// How many rows, at most, to add in a row to the `added_column` table with the same number of columns.
/// In an added TEXT column an integer becomes text of up to 20 characters, which takes 40 bytes in UTF-16. A cell with one, two or three
/// columns takes up to 12, 53 or 94 bytes. With two rows of each, that is 338 bytes, including 12 bytes of cell pointers and the 8-byte header.
/// The file format never allows less than 480 usable bytes, so they always fit on one leaf. Three rows of each take 503 bytes and could split.
pub const added_column_max_rows = 2;

/// Characters of 1 to 4 bytes in UTF-8. The last one is a surrogate pair in UTF-16.
const characters = [_][]const u8{ "a", "Z", "7", " ", "''", "|", "é", "あ", "列", "😀" };

/// The first rowid of the rows made for shapes. In an index, 0 and 1 take no bytes, and 2 to 127 take 1 byte.
const first_rowid = 2;

/// The largest record header of a row with a single blob.
const record_overhead = 4;

/// The length of the blob that makes the payload exactly `payload` bytes. An index entry also holds a 1-byte rowid.
fn blobLength(tree: Tree, payload: u32) u32 {
    const rowid_size: u32 = switch (tree) {
        .table => 0,
        .index => 2, // The type and the value.
    };
    // The header length takes 1 byte. The type of a blob is a varint of 12 + 2 * length.
    for (1..4) |type_size| {
        const length = payload - rowid_size - 1 - @as(u32, @intCast(type_size));
        const bits = std.math.log2_int(u32, 12 + 2 * length) + 1;
        if (std.math.divCeil(u32, bits, 7) catch unreachable == type_size) return length;
    }
    unreachable; // Only sizes where the type gets longer cannot be made, and no edge of the chosen page sizes is one of them.
}

const Builder = struct {
    arena: Allocator,
    random: std.Random,
    out: std.ArrayList(u8) = .empty,

    /// Settings of the file. They all work only before the first page is written.
    fn settings(self: *Builder, config: Config) !void {
        try self.print("PRAGMA page_size = {d};\n", .{config.page_size});
        try self.print("PRAGMA encoding = '{s}';\n", .{config.encoding.pragma()});
        if (config.reserve) |reserve| try self.print(".filectrl reserve_bytes {d}\n", .{reserve});
        // Setting auto_vacuum to anything but 0 fixes the format of the file, and later settings are silently ignored. So it comes last.
        try self.print("PRAGMA auto_vacuum = {d};\n", .{@backingInt(config.auto_vacuum)});
    }

    fn table(self: *Builder, name: []const u8) !void {
        // `v` has no type, so any value goes in unchanged.
        const others = self.below(4);
        const v_position = self.below(others + 1);
        const alias = self.below(2) == 0;
        try self.print("CREATE TABLE {s}(", .{name});
        // The column that is an alias of the rowid is stored as NULL in the row.
        if (alias) try self.print("id INTEGER PRIMARY KEY, ", .{});
        for (0..others) |i| {
            if (i == v_position) try self.print("v, ", .{});
            try self.print("c{d}{s}, ", .{ i, column_types[self.below(column_types.len)] });
        }
        if (v_position == others) try self.print("v, ", .{});
        self.out.items.len -= ", ".len;
        try self.print(");\n", .{});

        const values = try self.arena.alloc([]const u8, edge_values.len + self.below(60));
        @memcpy(values[0..edge_values.len], &edge_values);
        for (values[edge_values.len..]) |*v| v.* = try self.value();
        self.random.shuffleWithIndex([]const u8, values, u32);

        // If sqlite3 chose, rowids after the largest possible one would be random. So choose them all here.
        var rowids: std.AutoArrayHashMapUnmanaged(i64, void) = .empty;
        for (edge_rowids) |rowid| try rowids.put(self.arena, rowid, {});
        while (rowids.count() < values.len) try rowids.put(self.arena, self.integer(), {});
        self.random.shuffleWithIndex(i64, rowids.keys(), u32);

        for (values, rowids.keys()) |v, rowid| {
            try self.print("INSERT INTO {s}({s}, v", .{ name, if (alias) "id" else "rowid" });
            for (0..others) |i| try self.print(", c{d}", .{i});
            try self.print(") VALUES ({d}, {s}", .{ rowid, v });
            for (0..others) |_| try self.print(", {s}", .{try self.value()});
            try self.print(");\n", .{});
        }
    }

    /// Makes one table for a shape and adds its rows.
    fn shape(self: *Builder, kind: Shape, usable: u32) !void {
        const name = @tagName(kind);
        try self.print("CREATE TABLE {s}(v);\n", .{name});
        if (!std.mem.eql(u8, kind.treeName(), name)) try self.print("CREATE INDEX {s} ON {s}(v);\n", .{ kind.treeName(), name });

        if (kind.edge()) |edge| return self.blobRow(name, first_rowid, blobLength(edge.tree, edge.payload(usable)));
        switch (kind) {
            .deep_table => {
                // Only one row fits on a leaf. The large rowid makes each cell of an interior page 13 bytes, plus 2 bytes for its pointer.
                const max = maxLocal(.table, usable);
                const rowid = std.math.maxInt(i64) / 2;
                for (0..usable / 15 + 2) |i| {
                    const payload = max - self.below(max / 3);
                    try self.blobRow(name, rowid + @as(i64, @intCast(i)), payload - record_overhead);
                }
            },
            .deep_index => {
                // A page holds at most 4 of these, so a tree of depth 2 has room for only 24.
                for (0..30) |i| {
                    try self.blobRow(name, first_rowid + @as(i64, @intCast(i)), blobLength(.index, maxLocal(.index, usable)));
                }
            },
            .overflow_chain => {
                // Even if X bytes stay on the page, the rest needs more than 3 pages.
                const length = maxLocal(.table, usable) + 3 * usable + self.below(usable);
                try self.blobRow(name, first_rowid, length);
            },
            .deleted_rows => {
                for (1..41) |rowid| try self.blobRow(name, @intCast(rowid), 5 + self.below(26));
                // Deleting from the last leaf can merge it with its neighbor, which repacks the leaf and removes the gaps. So delete only from the front.
                try self.print("DELETE FROM {s} WHERE rowid <= 20 AND rowid % 3 = 1;\n", .{name});
            },
            .split_freelist => {
                // One trunk page can list at most U/4-2 pages. The content is deleted later, so zeros will do.
                try self.print("INSERT INTO {s} VALUES (zeroblob({d}));\n", .{ name, (usable / 4 + 8) * usable });
            },
            else => unreachable, // The edge shapes were handled above.
        }
    }

    /// Makes the table or tables for one form and adds their rows.
    fn tableForm(self: *Builder, form: TableForm) !void {
        const name = @tagName(form);
        switch (form) {
            .added_column => {
                // Rows are added after each new column, so there are rows with one, two and three columns.
                try self.print("CREATE TABLE {s}(v);\n", .{name});
                for (0..3) |added| {
                    if (added > 0) {
                        const default = added_defaults[self.below(added_defaults.len)];
                        try self.print("ALTER TABLE {s} ADD COLUMN a{d}{s} DEFAULT {s};\n", .{
                            name, added, column_types[self.below(column_types.len)], default,
                        });
                    }
                    for (0..1 + self.below(added_column_max_rows)) |_| {
                        try self.print("INSERT INTO {s} VALUES ({d}", .{ name, self.integer() });
                        for (0..added) |_| try self.print(", {d}", .{self.integer()});
                        try self.print(");\n", .{});
                    }
                }
            },
            .without_rowid_index => {
                // In the record the primary key columns come first, unlike in the declaration. `n` keeps the primary keys unique.
                try self.print("CREATE TABLE {s}(v, n, k, PRIMARY KEY (k, n)) WITHOUT ROWID;\n", .{name});
                try self.print("CREATE INDEX {s}{s} ON {s}(v);\n", .{ name, index_suffix, name });
                for (0..20 + self.below(40)) |n| {
                    try self.print("INSERT INTO {s} VALUES ({s}, {d}, {d});\n", .{ name, try self.value(), n, self.integer() });
                }
            },
            .autoincrement_rowid => {
                try self.print("CREATE TABLE {s}(id INTEGER PRIMARY KEY AUTOINCREMENT, v);\n", .{name});
                const rows = 5 + self.below(10);
                for (0..rows) |_| try self.print("INSERT INTO {s}(v) VALUES ({s});\n", .{ name, try self.value() });
                try self.print("DELETE FROM {s} WHERE id > {d};\n", .{ name, rows - 1 - self.below(3) });
            },
            .many_tables => {
                // This is more than 30 even without the other tables.
                for (1..32) |number| {
                    try self.print("CREATE TABLE {s}_{d}(v);\n", .{ name, number });
                    try self.print("INSERT INTO {s}_{d} VALUES ({d});\n", .{ name, number, self.integer() });
                }
            },
        }
    }

    fn blobRow(self: *Builder, name: []const u8, rowid: i64, length: u32) !void {
        const bytes = try self.arena.alloc(u8, length);
        self.random.bytes(bytes);
        try self.print("INSERT INTO {s}(rowid, v) VALUES ({d}, x'{x}');\n", .{ name, rowid, bytes });
    }

    /// Makes one SQL value.
    fn value(self: *Builder) ![]const u8 {
        switch (self.below(6)) {
            0 => return edge_values[self.below(edge_values.len)],
            1, 2 => return std.fmt.allocPrint(self.arena, "{d}", .{self.integer()}),
            3 => {
                const real: f64 = @bitCast(self.random.int(u64));
                // Infinity and NaN cannot be written as SQL numbers.
                return if (std.math.isFinite(real)) std.fmt.allocPrint(self.arena, "{e}", .{real}) else "0.5";
            },
            4 => {
                var text: std.ArrayList(u8) = .empty;
                try text.append(self.arena, '\'');
                for (0..self.below(80)) |_| try text.appendSlice(self.arena, characters[self.below(characters.len)]);
                try text.append(self.arena, '\'');
                return text.items;
            },
            5 => {
                const bytes = try self.arena.alloc(u8, self.below(100));
                self.random.bytes(bytes);
                return std.fmt.allocPrint(self.arena, "x'{x}'", .{bytes});
            },
            else => unreachable,
        }
    }

    /// An integer, with every width about equally likely.
    fn integer(self: *Builder) i64 {
        const width = integer_widths[self.below(integer_widths.len)];
        const magnitude = self.random.intRangeAtMost(i64, width.low, width.high);
        return if (self.random.boolean()) ~magnitude else magnitude;
    }

    /// Chooses with u32, so that the sequence does not depend on the word size of the machine.
    fn below(self: *Builder, limit: u32) u32 {
        return self.random.uintLessThan(u32, limit);
    }

    fn print(self: *Builder, comptime format: []const u8, args: anytype) !void {
        try self.out.print(self.arena, format, args);
    }
};
