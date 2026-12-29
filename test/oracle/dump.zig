//! Writes the contents of a database made by the real sqlite3 as text in a fixed form, and compares such texts.
//!
//! Each line is one row, in the form `rowid|type:value|...`. Rows are in rowid order.
//! For a `WITHOUT ROWID` table the rowid part is empty, as in `|type:value|...`, and rows are in primary key order.
//! Integers are decimal, reals are the 8 bytes of IEEE 754 (big-endian) in hexadecimal, and text and blobs are their bytes in hexadecimal.
//! NULL is only the type `null`. The bytes of text are in the encoding of the database.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Sqlite3 = @import("sqlite3.zig").Sqlite3;
const Workspace = @import("workspace.zig").Workspace;

/// About how long the SQL passed at one time may be. On Linux, the limit for one argument can be as small as 128 KiB.
const sql_target = 64 * 1024;

/// Writes out every row of `table` in `database`. Every row ends with a newline.
/// It is an error if other columns use up all the names that read the rowid.
/// If sqlite3 fails, writes its message to `log`.
pub fn dumpTable(arena: Allocator, workspace: Workspace, sqlite3: Sqlite3, database: []const u8, table: []const u8, log: *Io.Writer) ![]const u8 {
    // Receive the names as JSON strings, so that each stays on one line even if it contains a newline. Columns with a hidden value of 1 are not in `SELECT *` either.
    const list_columns = try std.fmt.allocPrint(
        arena,
        "SELECT json_quote(name) FROM pragma_table_xinfo('{s}') WHERE hidden <> 1 ORDER BY cid;",
        .{try std.mem.replaceOwned(u8, arena, table, "'", "''")},
    );
    const listed = try query(arena, workspace, sqlite3, database, list_columns, log);
    var columns: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.tokenizeAny(u8, listed, "\r\n");
    while (lines.next()) |line| {
        try columns.append(arena, try std.json.parseFromSliceLeaky([]const u8, arena, line, .{}));
    }
    if (columns.items.len == 0) {
        try log.print("no such table: {s}\n", .{table});
        return error.NoSuchTable;
    }

    const primary_key = try primaryKeyOrder(arena, workspace, sqlite3, database, table, log);
    // For a `WITHOUT ROWID` table, read an empty string instead of the rowid, just to have the same number of rows.
    const rowid = if (primary_key != null) "''" else rowidName(columns.items) orelse {
        try log.print("the rowid of {s} is hidden by its columns\n", .{table});
        return error.RowidHidden;
    };
    const source = try std.fmt.allocPrint(arena, " FROM {s} ORDER BY {s};", .{ try quoteName(arena, table), primary_key orelse rowid });

    // The SQL for a table with many columns does not fit in one argument, so read the columns in several parts and join them row by row afterwards.
    // Do not pass it in a file or on standard input. sqlite3 shortens CRLF at the end of a line, which can change a name.
    var parts: std.ArrayList([]const u8) = .empty;
    const rowids = try std.fmt.allocPrint(arena, "SELECT {s}{s}", .{ rowid, source });
    try parts.append(arena, try query(arena, workspace, sqlite3, database, rowids, log));
    var next: usize = 0;
    while (next < columns.items.len) {
        var sql: Io.Writer.Allocating = .init(arena);
        // The list mode of sqlite3 puts the `|` between the columns.
        try sql.writer.writeAll("SELECT ");
        const first = next;
        while (next < columns.items.len and sql.written().len < sql_target) : (next += 1) {
            if (next > first) try sql.writer.writeAll(", ");
            try writeValueSql(&sql.writer, try quoteName(arena, columns.items[next]));
        }
        try sql.writer.writeAll(source);
        try parts.append(arena, try query(arena, workspace, sqlite3, database, sql.written(), log));
    }
    return joinLines(arena, parts.items, log);
}

/// Writes SQL that turns the value of `expression` into the text `type:value`.
pub fn writeValueSql(writer: *Io.Writer, expression: []const u8) !void {
    try writer.print(
        \\CASE typeof({0s})
        \\ WHEN 'null' THEN 'null'
        \\ WHEN 'integer' THEN 'integer:' || {0s}
        \\ WHEN 'real' THEN 'real:' || hex(ieee754_to_blob({0s}))
        \\ ELSE typeof({0s}) || ':' || hex(CAST({0s} AS BLOB)) END
    , .{expression});
}

/// One term of the primary key of a `WITHOUT ROWID` table.
pub const KeyTerm = struct {
    name: []const u8,
    collation: []const u8,
    descending: bool,

    /// Writes one `ORDER BY` term that sorts `column` the way the primary key does.
    pub fn writeOrder(self: KeyTerm, arena: Allocator, writer: *Io.Writer, column: []const u8) !void {
        try writer.print("{s} COLLATE {s}{s}", .{ column, try quoteName(arena, self.collation), if (self.descending) " DESC" else "" });
    }
};

/// Returns the terms of the primary key of a `WITHOUT ROWID` table, in order. Returns none for a table with a rowid.
/// What counts is the collation and direction written in the primary key, not in the column, so this reads them from the primary key index.
pub fn primaryKey(arena: Allocator, workspace: Workspace, sqlite3: Sqlite3, database: []const u8, table: []const u8, log: *Io.Writer) ![]const KeyTerm {
    const list_terms = try std.fmt.allocPrint(
        arena,
        \\SELECT json_array(x.name, x.coll, x."desc")
        \\ FROM pragma_table_list('{0s}') AS t, pragma_index_list('{0s}') AS l, pragma_index_xinfo(l.name) AS x
        \\ WHERE t.schema = 'main' AND t.wr AND l.origin = 'pk' AND x."key" ORDER BY x.seqno;
    ,
        .{try std.mem.replaceOwned(u8, arena, table, "'", "''")},
    );
    const listed = try query(arena, workspace, sqlite3, database, list_terms, log);
    var terms: std.ArrayList(KeyTerm) = .empty;
    var lines = std.mem.tokenizeAny(u8, listed, "\r\n");
    while (lines.next()) |line| {
        const name, const collation, const descending = try std.json.parseFromSliceLeaky(struct { []const u8, []const u8, u1 }, arena, line, .{});
        try terms.append(arena, .{ .name = name, .collation = collation, .descending = descending == 1 });
    }
    return terms.items;
}

/// For a `WITHOUT ROWID` table, returns the `ORDER BY` terms for primary key order. Returns null for a table with a rowid.
fn primaryKeyOrder(arena: Allocator, workspace: Workspace, sqlite3: Sqlite3, database: []const u8, table: []const u8, log: *Io.Writer) !?[]const u8 {
    const terms = try primaryKey(arena, workspace, sqlite3, database, table, log);
    if (terms.len == 0) return null;
    var order: Io.Writer.Allocating = .init(arena);
    for (terms, 0..) |term, i| {
        if (i > 0) try order.writer.writeAll(", ");
        try term.writeOrder(arena, &order.writer, try quoteName(arena, term.name));
    }
    return order.written();
}

/// Writes out every table of `database`. `sqlite_schema` comes first, then the others in the order of their names.
/// Each table starts with a line `table "name"`, with the name as a JSON string, followed by the lines of `dumpTable`.
pub fn dumpDatabase(arena: Allocator, workspace: Workspace, sqlite3: Sqlite3, database: []const u8, log: *Io.Writer) ![]const u8 {
    const list_tables = "SELECT json_quote(name) FROM sqlite_schema WHERE type = 'table' ORDER BY name;";
    const listed = try query(arena, workspace, sqlite3, database, list_tables, log);
    var out: Io.Writer.Allocating = .init(arena);
    try out.writer.print("table \"sqlite_schema\"\n{s}", .{try dumpTable(arena, workspace, sqlite3, database, "sqlite_schema", log)});
    var lines = std.mem.tokenizeAny(u8, listed, "\r\n");
    while (lines.next()) |line| {
        const table = try std.json.parseFromSliceLeaky([]const u8, arena, line, .{});
        try out.writer.print("table {s}\n{s}", .{ line, try dumpTable(arena, workspace, sqlite3, database, table, log) });
    }
    return out.written();
}

/// Joins `parts` row by row with `|`. It is an error if they do not have the same number of rows.
fn joinLines(arena: Allocator, parts: []const []const u8, log: *Io.Writer) ![]const u8 {
    const count = std.mem.countScalar(u8, parts[0], '\n');
    for (parts) |part| {
        if (std.mem.countScalar(u8, part, '\n') == count) continue;
        try log.writeAll("the number of rows changed while dumping\n");
        return error.RowCountChanged;
    }
    const rests = try arena.dupe([]const u8, parts);
    var joined: Io.Writer.Allocating = .init(arena);
    for (0..count) |_| {
        for (rests, 0..) |*rest, i| {
            if (i > 0) try joined.writer.writeByte('|');
            try joined.writer.writeAll(std.mem.trimEnd(u8, takeLine(rest), "\n"));
        }
        try joined.writer.writeByte('\n');
    }
    return joined.written();
}

test "oracle: parts of a dump join only when their rows match" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var log: Io.Writer.Allocating = .init(arena);
    try std.testing.expectEqualStrings("1|a|b\n2|c|d\n", try joinLines(arena, &.{ "1\n2\n", "a\nc\n", "b\nd\n" }, &log.writer));
    try std.testing.expectError(error.RowCountChanged, joinLines(arena, &.{ "1\n2\n", "a\n" }, &log.writer));
    try std.testing.expectError(error.RowCountChanged, joinLines(arena, &.{ "1\n", "a\nb\n" }, &log.writer));
}

/// If a column has the same name, that column is read instead of the rowid, so choose an alias that is not used.
fn rowidName(columns: []const []const u8) ?[]const u8 {
    for ([_][]const u8{ "rowid", "_rowid_", "oid" }) |name| {
        for (columns) |column| {
            if (std.ascii.eqlIgnoreCase(column, name)) break;
        } else return name;
    }
    return null;
}

pub fn quoteName(arena: Allocator, name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "\"{s}\"", .{try std.mem.replaceOwned(u8, arena, name, "\"", "\"\"")});
}

/// Compares two dumps. If they differ, writes both versions of the first different line to `log` and returns `error.DumpMismatch`.
pub fn compare(expected: []const u8, actual: []const u8, log: *Io.Writer) !void {
    var expected_rest = expected;
    var actual_rest = actual;
    var number: usize = 1;
    while (expected_rest.len > 0 or actual_rest.len > 0) : (number += 1) {
        const expected_line = takeLine(&expected_rest);
        const actual_line = takeLine(&actual_rest);
        if (std.mem.eql(u8, expected_line, actual_line)) continue;
        try log.print("dumps differ at line {d}\n", .{number});
        try printLine(log, "expected", expected_line);
        try printLine(log, "actual", actual_line);
        return error.DumpMismatch;
    }
}

/// Takes the next line, including the newline at its end. Returns an empty string if there are no more lines.
fn takeLine(rest: *[]const u8) []const u8 {
    const end = if (std.mem.findScalar(u8, rest.*, '\n')) |newline| newline + 1 else rest.len;
    defer rest.* = rest.*[end..];
    return rest.*[0..end];
}

fn printLine(log: *Io.Writer, label: []const u8, line: []const u8) !void {
    if (line.len == 0) return log.print("  {s}: (no more lines)\n", .{label});
    if (line[line.len - 1] != '\n') return log.print("  {s}: {s} (no newline at the end)\n", .{ label, line });
    try log.print("  {s}: {s}", .{ label, line });
}

/// Passes only if the output of `PRAGMA integrity_check` is exactly one line, `ok`.
/// Otherwise writes the output to `log` and returns `error.IntegrityCheckFailed`.
pub fn checkIntegrity(arena: Allocator, workspace: Workspace, sqlite3: Sqlite3, database: []const u8, log: *Io.Writer) !void {
    const output = try query(arena, workspace, sqlite3, database, "PRAGMA integrity_check;", log);
    if (std.mem.eql(u8, output, "ok\n")) return;
    try log.print("integrity check of {s} failed:\n{s}\n", .{ database, output });
    return error.IntegrityCheckFailed;
}

/// Runs `sql` and returns the output. If sqlite3 fails, writes its message to `log`.
pub fn query(arena: Allocator, workspace: Workspace, sqlite3: Sqlite3, database: []const u8, sql: []const u8, log: *Io.Writer) ![]const u8 {
    // sqlite3 would create a missing file as an empty database, and even pass the integrity check on it.
    try workspace.dir.access(workspace.io, database, .{});
    const result = sqlite3.run(workspace, database, &.{sql}, .{}) catch |err| {
        try log.print("cannot run sqlite3 on {s}: {t}\n", .{ database, err });
        return err;
    };
    defer result.deinit(workspace.gpa);
    if (!result.term.success()) {
        try log.print("sqlite3 failed on {s} ({f}): {s}{s}\n", .{ database, result.term, result.stdout, result.stderr });
        return error.Sqlite3Failed;
    }
    return arena.dupe(u8, result.stdout);
}
