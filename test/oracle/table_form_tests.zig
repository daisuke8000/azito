//! Tests of the table forms that `data_gen.zig` makes. They look at the finished files, not at the SQL that was run.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;
const data_gen = @import("data_gen.zig");
const dump = @import("dump.zig");
const oracle = @import("sqlite3.zig");
const TableForm = data_gen.TableForm;
const TableForms = data_gen.TableForms;
const Workspace = @import("workspace.zig").Workspace;

/// The fixed seeds run from 0 up to this number.
const seed_count = 50;

/// The seed for trying to stop a form.
const stopping_seed = 10;

test "table forms: the fixed seeds make every form in sound files" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            for (0..seed_count) |seed| {
                errdefer std.debug.print("seed {d}\n", .{seed});
                var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                var log: Io.Writer.Allocating = .init(arena);
                errdefer std.debug.print("{s}", .{log.written()});

                const made = try data_gen.create(arena, space, sqlite3, seed, &log.writer);
                try dump.checkIntegrity(arena, space, sqlite3, made.database, &log.writer);
                // No form depends on the settings, so every seed has them all.
                try expectForms(try findForms(arena, space, sqlite3, made.database, &log.writer), &log.writer);
            }
        }
    }.run);
}

test "table forms: stopping one form fails only its own check" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            for (std.enums.values(TableForm)) |stopped| {
                errdefer std.debug.print("stopped {t}\n", .{stopped});
                var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                var log: Io.Writer.Allocating = .init(arena);
                errdefer std.debug.print("{s}", .{log.written()});

                var forms: TableForms = .full;
                forms.remove(stopped);
                const made = try data_gen.createParts(arena, space, sqlite3, stopping_seed, .{ .forms = forms }, &log.writer);
                try dump.checkIntegrity(arena, space, sqlite3, made.database, &log.writer);
                const found = try findForms(arena, space, sqlite3, made.database, &log.writer);
                try testing.expectEqualStrings("", log.written());
                try testing.expectError(error.FormMissing, expectForms(found, &log.writer));
                try testing.expectEqualStrings(try std.fmt.allocPrint(arena, "missing form: {t}\n", .{stopped}), log.written());
                try space.dir.deleteFile(space.io, made.database);
            }
        }
    }.run);
}

test "table forms: rewriting the old rows removes the added column form" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}", .{log.written()});

            const made = try data_gen.create(arena, space, sqlite3, stopping_seed, &log.writer);
            // The definition of the table and the values that can be read stay the same, but the added columns are now written in the rows.
            _ = try dump.query(arena, space, sqlite3, made.database, "UPDATE added_column SET v = v;", &log.writer);
            var wanted: TableForms = .full;
            wanted.remove(.added_column);
            try testing.expectEqual(wanted, try findForms(arena, space, sqlite3, made.database, &log.writer));
        }
    }.run);
}

test "table forms: the widest added column rows fit in one leaf of the smallest page" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}", .{log.written()});

            // A page with the smallest possible usable size, 480. In a TEXT column, integers become UTF-16 text.
            var sql: Io.Writer.Allocating = .init(arena);
            try sql.writer.writeAll(
                \\PRAGMA page_size = 512;
                \\PRAGMA encoding = 'UTF-16le';
                \\.filectrl reserve_bytes 32
                \\CREATE TABLE added_column(v);
                \\
            );
            const widest = std.math.minInt(i64);
            for (0..3) |added| {
                if (added > 0) try sql.writer.print("ALTER TABLE added_column ADD COLUMN a{d} TEXT DEFAULT 0;\n", .{added});
                for (0..data_gen.added_column_max_rows) |_| {
                    try sql.writer.print("INSERT INTO added_column VALUES ({d}", .{widest});
                    for (0..added) |_| try sql.writer.print(", {d}", .{widest});
                    try sql.writer.writeAll(");\n");
                }
            }
            try space.dir.writeFile(space.io, .{ .sub_path = "widest.sql", .data = sql.written() });
            const result = try sqlite3.run(space, "widest.db", &.{".read widest.sql"}, .{});
            defer result.deinit(space.gpa);
            try testing.expectEqualStrings("", result.stderr);
            try testing.expect(result.term.success());
            try testing.expect(try hasShortRow(arena, space, sqlite3, "widest.db", &log.writer));
            try testing.expect(try isTrue(arena, space, sqlite3, "widest.db",
                \\SELECT count(*) FROM dbstat WHERE name = 'added_column';
            , &log.writer));
        }
    }.run);
}

/// Checks that every form is there. Writes the names of the missing ones to `log`.
fn expectForms(found: TableForms, log: *Io.Writer) !void {
    var missing = found.complement().iterator();
    var failed = false;
    while (missing.next()) |form| {
        try log.print("missing form: {t}\n", .{form});
        failed = true;
    }
    if (failed) return error.FormMissing;
}

/// Collects the forms that are in the finished file.
fn findForms(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, database: []const u8, log: *Io.Writer) !TableForms {
    var found: TableForms = .empty;
    for (std.enums.values(TableForm)) |form| {
        const has_form = switch (form) {
            .added_column => try hasShortRow(arena, space, sqlite3, database, log),
            // An index whose `origin` is `c` was made with `CREATE INDEX`, and not for a primary key or UNIQUE.
            .without_rowid_index => try isTrue(arena, space, sqlite3, database,
                \\SELECT count(*) > 0 FROM pragma_table_list AS t, pragma_index_list(t.name) AS l
                \\ WHERE t.schema = 'main' AND t.wr AND l.origin = 'c'
                \\ AND EXISTS (SELECT 1 FROM dbstat WHERE name = l.name AND ncell > 0);
            , log),
            // `sqlite_sequence` is made only when there is an `AUTOINCREMENT` table.
            .autoincrement_rowid => try isTrue(arena, space, sqlite3, database,
                \\SELECT count(*) FROM sqlite_schema WHERE name = 'sqlite_sequence';
            , log) and try isTrue(arena, space, sqlite3, database,
                \\SELECT count(*) FROM sqlite_sequence
                \\ WHERE name = 'autoincrement_rowid' AND seq > (SELECT max(id) FROM autoincrement_rowid);
            , log),
            .many_tables => try isTrue(arena, space, sqlite3, database,
                \\SELECT count(*) > 30 FROM sqlite_schema WHERE type = 'table';
            , log),
        };
        if (has_form) found.insert(form);
    }
    return found;
}

/// The answer of `sql`, which returns 0 or 1.
fn isTrue(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, database: []const u8, sql: []const u8, log: *Io.Writer) !bool {
    const output = try dump.query(arena, space, sqlite3, database, sql, log);
    if (std.mem.eql(u8, output, "1\n")) return true;
    if (std.mem.eql(u8, output, "0\n")) return false;
    try log.print("unexpected output: {s}\n", .{output});
    return error.UnexpectedOutput;
}

/// Whether some row does not have a column with a default in its record. SQL would fill in the default and hide this, so look at the bytes of the page.
fn hasShortRow(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, database: []const u8, log: *Io.Writer) !bool {
    const output = try dump.query(arena, space, sqlite3, database,
        \\SELECT (SELECT max(cid) FROM pragma_table_info('added_column') WHERE dflt_value IS NOT NULL), hex(data)
        \\ FROM sqlite_schema AS s, sqlite_dbpage WHERE s.name = 'added_column' AND pgno = s.rootpage;
    , log);
    if (output.len == 0) return false;
    const last_default, const hex = std.mem.cutScalar(u8, std.mem.trimEnd(u8, output, "\n"), '|') orelse return error.UnexpectedOutput;
    // Empty if no column has a default.
    if (last_default.len == 0) return false;
    const column = try std.fmt.parseInt(usize, last_default, 10);
    const page = try std.fmt.hexToBytes(try arena.alloc(u8, hex.len / 2), hex);

    // A leaf page of a table. The rows put in this table always fit on one leaf, so the root is that leaf.
    try testing.expectEqual(0x0d, page[0]);
    const cells = std.mem.readInt(u16, page[3..5], .big);
    for (0..cells) |i| {
        const start = std.mem.readInt(u16, page[8 + 2 * i ..][0..2], .big);
        // The payload length, the rowid, the length of the record header, and the type of each column. The values are integers or text of at most 40 bytes, so each of these fits in 1 byte.
        const head = page[start..][0..3];
        for (head) |byte| try testing.expect(byte < 0x80);
        const columns = head[2] - 1;
        if (columns <= column) return true;
    }
    return false;
}
