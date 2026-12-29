//! Tests that read rows written by the real sqlite3 with `azito.record`, and compare them with the answers of sqlite3.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;
const azito = @import("azito");
const dump = @import("dump.zig");
const oracle = @import("sqlite3.zig");
const Workspace = @import("workspace.zig").Workspace;

const Encoding = struct { name: []const u8, header_value: u32, utf16: ?std.builtin.Endian };

const encodings = [_]Encoding{
    .{ .name = "UTF-8", .header_value = 1, .utf16 = null },
    .{ .name = "UTF-16le", .header_value = 2, .utf16 = .little },
    .{ .name = "UTF-16be", .header_value = 3, .utf16 = .big },
};

const Row = struct { rowid: i64, payload: []const u8 };

/// Reads the rows of table `t` from the file in rowid order. The table must fit on one leaf and have no overflow pages.
fn readRows(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, database: []const u8, encoding: Encoding, log: *Io.Writer) ![]const Row {
    const root_text = try dump.query(arena, space, sqlite3, database, "SELECT rootpage FROM sqlite_schema WHERE name = 't';", log);
    const root = try std.fmt.parseInt(usize, std.mem.trimEnd(u8, root_text, "\n"), 10);
    const file = try space.dir.readFileAlloc(space.io, database, arena, .limited(16 * 1024 * 1024));
    try testing.expectEqual(encoding.header_value, std.mem.readInt(u32, file[56..60], .big));
    // A page size of 65536 is written as 1.
    try testing.expectEqual(1, std.mem.readInt(u16, file[16..18], .big));
    const page_size = 65536;
    const usable = page_size - @as(usize, file[20]);
    const page = file[(root - 1) * page_size ..][0..page_size];
    try testing.expectEqual(13, page[0]); // A table leaf.

    const rows = try arena.alloc(Row, std.mem.readInt(u16, page[3..5], .big));
    for (rows, 0..) |*row, i| {
        const cell = page[std.mem.readInt(u16, page[8 + i * 2 ..][0..2], .big)..];
        const len = try azito.number.readVarint(cell);
        const rowid = try azito.number.readVarint(cell[len.len..]);
        try testing.expect(len.value <= usable - 35);
        row.* = .{ .rowid = rowid.signed(), .payload = cell[len.len + rowid.len ..][0..@intCast(len.value)] };
    }
    return rows;
}

/// Writes a value in the form of `dump.zig`.
fn writeValue(out: *Io.Writer, value: azito.record.Value) !void {
    switch (value) {
        .null => try out.writeAll("null"),
        .integer => |integer| try out.print("integer:{d}", .{integer}),
        .real => |real| try out.print("real:{X:0>16}", .{@as(u64, @bitCast(real))}),
        .text => |bytes| try out.print("text:{X}", .{bytes}),
        .blob => |bytes| try out.print("blob:{X}", .{bytes}),
    }
}

/// Makes a new database with `encoding`, and runs `commands` in order.
fn createDatabase(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, encoding: Encoding, commands: []const []const u8) ![]const u8 {
    const database = try std.fmt.allocPrint(arena, "{s}.db", .{encoding.name});
    const settings = try std.fmt.allocPrint(arena, "PRAGMA page_size = 65536; PRAGMA encoding = '{s}';", .{encoding.name});
    const result = try sqlite3.run(space, database, try std.mem.concat(arena, []const u8, &.{ &.{settings}, commands }), .{});
    defer result.deinit(space.gpa);
    if (!result.term.success()) {
        std.debug.print("cannot create {s}: {s}\n", .{ database, result.stderr });
        return error.CannotCreateDatabase;
    }
    return database;
}

/// The limits of every integer width, and the numbers just outside them.
const integers = blk: {
    var values: []const i64 = &.{ 0, 1, -1, 2 };
    for ([_]type{ i8, i16, i24, i32, i48 }) |T| {
        const min: i64 = std.math.minInt(T);
        const max: i64 = std.math.maxInt(T);
        values = values ++ .{ min - 1, min, min + 1, max - 1, max, max + 1 };
    }
    break :blk values ++ .{ std.math.minInt(i64), std.math.minInt(i64) + 1, std.math.maxInt(i64) - 1, std.math.maxInt(i64) };
};

/// SQL expressions for values other than integers.
const expressions = [_][]const u8{
    "NULL",
    "0.0",
    "-0.0",
    "1.0",
    "-1.5",
    "0.1",
    "5e-324",
    "2.2250738585072014e-308",
    "1.7976931348623157e308",
    "9e999",
    "-9e999",
    "''",
    "x''",
    "x'00'",
    "x'00ff7c0a'",
    "'a'",
    "'a' || char(0, 10) || 'b'",
    // The limits of the UTF-8 lengths and of the surrogates.
    "char(0x7f, 0x80, 0x7ff, 0x800, 0xd7ff, 0xe000, 0xffff, 0x10000, 0x1f600, 0x10ffff)",
    // The limits where the varint of the type number takes 1, 2 or 3 bytes. In UTF-16, text is twice as long as this.
    "zeroblob(57)",
    "zeroblob(58)",
    "zeroblob(8185)",
    "zeroblob(8186)",
    "printf('%.*c', 57, 'x')",
    "printf('%.*c', 58, 'x')",
    "printf('%.*c', 4093, 'x')",
    "printf('%.*c', 8185, 'x')",
    "printf('%.*c', 8186, 'x')",
};

test "record: rows written by sqlite3 are read as sqlite3 reads them" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            for (encodings) |encoding| {
                errdefer std.debug.print("encoding {s}\n", .{encoding.name});
                try checkEncoding(space, sqlite3, encoding);
            }
        }
    }.run);
}

fn checkEncoding(space: Workspace, sqlite3: oracle.Sqlite3, encoding: Encoding) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var log: Io.Writer.Allocating = .init(arena);
    errdefer std.debug.print("{s}", .{log.written()});

    // The columns have no type, so values are stored with the type they are written with.
    var sql: Io.Writer.Allocating = .init(arena);
    try sql.writer.writeAll("CREATE TABLE t(a, b, c); BEGIN;");
    for (integers) |integer| try sql.writer.print("INSERT INTO t VALUES (7, {d}, 'z');", .{integer});
    for (expressions) |expression| try sql.writer.print("INSERT INTO t VALUES (7, {s}, 'z');", .{expression});
    try sql.writer.writeAll("COMMIT;");
    const database = try createDatabase(arena, space, sqlite3, encoding, &.{sql.written()});

    const rows = try readRows(arena, space, sqlite3, database, encoding, &log.writer);
    try testing.expectEqual(integers.len + expressions.len, rows.len);
    var actual: Io.Writer.Allocating = .init(arena);
    // Checks that every type number was really tried. From 12 and 13 on, empty values count separately from longer ones.
    var seen: [16]bool = @splat(false);
    for (rows) |row| {
        const header_len = try azito.number.readVarint(row.payload);
        const first = try azito.number.readVarint(row.payload[header_len.len..]);
        const second = try azito.number.readVarint(row.payload[header_len.len + first.len ..]);
        seen[@intCast(if (second.value < 14) second.value else 14 + second.value % 2)] = true;

        try actual.writer.print("{d}", .{row.rowid});
        var reader: azito.record.Reader = try .init(row.payload);
        while (try reader.next()) |value| {
            try actual.writer.writeByte('|');
            try writeValue(&actual.writer, value);
        }
        try actual.writer.writeByte('\n');
        try testing.expectEqual(3, reader.count);
    }
    for (seen, 0..) |was_seen, serial_type| {
        errdefer std.debug.print("serial type {d}\n", .{serial_type});
        try testing.expectEqual(serial_type != 10 and serial_type != 11, was_seen);
    }
    try dump.compare(try dump.dumpTable(arena, space, sqlite3, database, "t", &log.writer), actual.written(), &log.writer);
}

test "record: rows written before a column was added have fewer values" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}", .{log.written()});
            const database = try createDatabase(arena, space, sqlite3, encodings[0], &.{
                "CREATE TABLE t(a, b);",
                "INSERT INTO t VALUES (5, NULL);",
                "ALTER TABLE t ADD COLUMN c DEFAULT 'later';",
                "INSERT INTO t VALUES (6, NULL, 'x');",
            });
            const rows = try readRows(arena, space, sqlite3, database, encodings[0], &log.writer);
            try testing.expectEqual(2, rows.len);
            for (rows, [_]usize{ 2, 3 }) |row, count| {
                var reader: azito.record.Reader = try .init(row.payload);
                while (try reader.next()) |_| {}
                try testing.expectEqual(count, reader.count);
            }
        }
    }.run);
}

test "text: UTF-16 written by sqlite3 is converted as sqlite3 converts it" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            for (encodings) |encoding| {
                const endian = encoding.utf16 orelse continue;
                errdefer std.debug.print("encoding {s}\n", .{encoding.name});
                var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                var log: Io.Writer.Allocating = .init(arena);
                errdefer std.debug.print("{s}", .{log.written()});
                // The output is split into lines, so leave out newlines and the control characters that sqlite3 rewrites.
                const database = try createDatabase(arena, space, sqlite3, encoding, &.{
                    "CREATE TABLE t(a);",
                    "INSERT INTO t VALUES (''), ('abc'), ('あ|é'), (char(0xa0, 0x7ff, 0x800, 0xd7ff, 0xe000, 0xfffd, 0x10000, 0x1f600, 0x10ffff));",
                });
                var actual: Io.Writer.Allocating = .init(arena);
                for (try readRows(arena, space, sqlite3, database, encoding, &log.writer)) |row| {
                    var reader: azito.record.Reader = try .init(row.payload);
                    const value = (try reader.next()).?;
                    try actual.writer.print("{s}\n", .{try azito.text.utf16ToUtf8(arena, value.text, endian)});
                }
                const expected = try dump.query(arena, space, sqlite3, database, "SELECT a FROM t ORDER BY rowid;", &log.writer);
                try testing.expectEqualStrings(expected, actual.written());
            }
        }
    }.run);
}
