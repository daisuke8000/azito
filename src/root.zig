//! Reads SQLite 3 database files.

const std = @import("std");
const build_options = @import("build_options");

/// The version in `build.zig.zon`.
pub const version: []const u8 = build_options.version;

/// A database opened for reading only. Other programs start here.
pub const Database = @import("database.zig").Database;
/// The types of the tables, cursors, and values that `Database` returns.
pub const database = @import("database.zig");
/// The interface that every read and write goes through.
pub const Storage = @import("storage.zig").Storage;
/// A clock passed in from outside.
pub const Clock = @import("storage.zig").Clock;
/// A `Storage` that works in memory only.
pub const MemStorage = @import("mem_storage.zig").MemStorage;
/// A clock that is advanced by hand.
pub const ManualClock = @import("mem_storage.zig").ManualClock;
/// A `Storage` that makes chosen operations fail. Used to test how failures are handled.
pub const FaultStorage = @import("fault_storage.zig").FaultStorage;
/// A `Storage` on real files of the OS.
pub const OsStorage = @import("os_storage.zig").OsStorage;
/// The functions of SQL that make one value from many rows.
pub const aggregate = @import("aggregate.zig");
/// Computes the arithmetic, bit, and `||` operators as sqlite3 does.
pub const arithmetic = @import("arithmetic.zig");
/// The file checker.
pub const check = @import("check.zig");
/// Compares two values in the order of sqlite3.
pub const compare = @import("compare.zig");
/// Combines the rows of several `SELECT`s.
pub const compound = @import("compound.zig");
/// Converts values between types as sqlite3 does for columns and `CAST`.
pub const convert = @import("convert.zig");
/// Reads `CREATE INDEX` statements.
pub const create_index = @import("create_index.zig");
/// Reads `CREATE TABLE` statements.
pub const create_table = @import("create_table.zig");
/// A cursor that walks the tree of a table and reads the content bytes of its rows.
pub const cursor = @import("cursor.zig");
/// Finds the rows of a `DISTINCT` that were there before.
pub const distinct = @import("distinct.zig");
/// Computes expressions from the values of one row.
pub const evaluate = @import("evaluate.zig");
/// The functions that SQL can call by name.
pub const functions = @import("functions.zig");
/// Reads the file header.
pub const header = @import("header.zig");
/// A cursor that walks the trees of indexes and `WITHOUT ROWID` tables.
pub const index_cursor = @import("index_cursor.zig");
/// Keeps the rows of a joined table in memory, to find them by their values.
pub const held_rows = @import("held_rows.zig");
/// Finds the rows that a `WHERE` lets through with an index.
pub const index_search = @import("index_search.zig");
/// Matches text against the patterns of `LIKE` and `GLOB`.
pub const like = @import("like.zig");
/// Reads and writes the numbers that appear in the file.
pub const number = @import("number.zig");
/// Reads overflow pages.
pub const overflow = @import("overflow.zig");
/// The page cache.
pub const pager = @import("pager.zig");
/// Runs `SELECT` statements. `Database.query` starts one, and `Database.prepare` reads one that can run many times.
pub const query = @import("query.zig");
/// Checks, before reading starts, whether it is safe to read the main file alone.
pub const read_start = @import("read_start.zig");
/// Converts between real numbers and decimal text.
pub const real_text = @import("real_text.zig");
/// Splits the content of a row into values.
pub const record = @import("record.zig");
/// Finds what the names in a `SELECT` statement stand for.
pub const resolve = @import("resolve.zig");
/// Finds which rowids a `WHERE` lets through.
pub const rowid_range = @import("rowid_range.zig");
/// Reads `sqlite_schema`.
pub const schema = @import("schema.zig");
/// Puts the rows of an `ORDER BY` in order.
pub const sort = @import("sort.zig");
/// Reads SQL expressions into trees.
pub const sql_expression = @import("sql_expression.zig");
/// Reads `SELECT` statements into trees.
pub const sql_select = @import("sql_select.zig");
/// Splits SQL statements into tokens.
pub const sql_token = @import("sql_token.zig");
/// Works out what the indexes of a table hold, and in which order.
pub const table_index = @import("table_index.zig");
/// Converts text encodings.
pub const text = @import("text.zig");
/// Reads a single tree page.
pub const tree_page = @import("tree_page.zig");

test {
    // Run the tests of the imported files too.
    _ = @import("storage.zig");
    _ = @import("mem_storage.zig");
    _ = @import("fault_storage.zig");
    _ = @import("open_files.zig");
    _ = @import("os_storage.zig");
    _ = @import("aggregate.zig");
    _ = @import("arithmetic.zig");
    _ = @import("check.zig");
    _ = @import("compare.zig");
    _ = @import("compound.zig");
    _ = @import("subquery.zig");
    _ = @import("conditions.zig");
    _ = @import("convert.zig");
    _ = @import("create_index.zig");
    _ = @import("create_table.zig");
    _ = @import("cursor.zig");
    _ = @import("database.zig");
    _ = @import("default_value.zig");
    _ = @import("distinct.zig");
    _ = @import("evaluate.zig");
    _ = @import("filesystem.zig");
    _ = @import("functions.zig");
    _ = @import("having.zig");
    _ = @import("header.zig");
    _ = @import("held_rows.zig");
    _ = @import("index_cursor.zig");
    _ = @import("index_search.zig");
    _ = @import("join_order.zig");
    _ = @import("like.zig");
    _ = @import("number.zig");
    _ = @import("overflow.zig");
    _ = @import("pager.zig");
    _ = @import("query.zig");
    _ = @import("read_start.zig");
    _ = @import("real_text.zig");
    _ = @import("record.zig");
    _ = @import("resolve.zig");
    _ = @import("rowid_range.zig");
    _ = @import("scan.zig");
    _ = @import("schema.zig");
    _ = @import("sort.zig");
    _ = @import("sql_expression.zig");
    _ = @import("sql_select.zig");
    _ = @import("sql_token.zig");
    _ = @import("table_index.zig");
    _ = @import("text.zig");
    _ = @import("tree_page.zig");
}

test "version is a semantic version" {
    _ = try std.SemanticVersion.parse(version);
}
