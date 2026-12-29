//! Tests that compare the entries, columns and affinities that `azito.schema` reads with the answers of the real sqlite3.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;
const azito = @import("azito");
const dump = @import("dump.zig");
const fixtures_tests = @import("fixtures_tests.zig");
const Opened = @import("cursor_tests.zig").Opened;
const oracle = @import("sqlite3.zig");
const schema_gen = @import("schema_gen.zig");
const Affinity = azito.create_table.Affinity;
const Schema = azito.schema.Schema;
const Workspace = @import("workspace.zig").Workspace;

const encodings = [_][]const u8{ "UTF-8", "UTF-16le", "UTF-16be" };

pub const seeds = [_]u64{ 0, 1, 2, 3, 4, std.math.maxInt(u64) };
pub const statement_count = 1000;

pub fn readSchema(space: Workspace, database: []const u8) !Schema {
    var opened: Opened = undefined;
    try opened.open(space, database);
    defer opened.deinit();
    return azito.schema.read(space.gpa, &opened.pager, opened.header);
}

/// Makes `database` by running `script` from a file.
pub fn create(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, database: []const u8, script: []const u8, log: *Io.Writer) !void {
    try space.dir.writeFile(space.io, .{ .sub_path = database, .data = "" });
    _ = try runScript(arena, space, sqlite3, database, script, log);
}

/// Lets the statements that follow change `sqlite_schema`, and lets sqlite3 open a database with statements that it cannot read.
/// Newer versions of the sqlite3 tool ignore `writable_schema` unless the protection is turned off. `.dbconfig` writes the value to stdout, so throw that away.
pub const allow_schema_changes =
    \\.output /dev/null
    \\.dbconfig defensive off
    \\.output
    \\PRAGMA writable_schema = ON;
    \\
;

/// Long SQL does not fit in an argument, so have sqlite3 read it from a file. It may shorten CRLF, but that does no harm, because the tests compare with the file that it makes.
pub fn runScript(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, database: []const u8, script: []const u8, log: *Io.Writer) ![]const u8 {
    try space.dir.writeFile(space.io, .{ .sub_path = "script.sql", .data = script });
    return dump.query(arena, space, sqlite3, database, ".read script.sql", log);
}

/// Writes text in hexadecimal, converted to the encoding of `database`. `hex` in sqlite3 writes text in the encoding of the file.
fn writeHex(writer: *Io.Writer, bytes: []const u8, encoding: ?azito.header.TextEncoding) !void {
    const endian: std.builtin.Endian = switch (encoding orelse .utf8) {
        .utf8 => return writer.print("{X}", .{bytes}),
        .utf16le => .little,
        .utf16be => .big,
    };
    var codepoints = (try std.unicode.Utf8View.init(bytes)).iterator();
    while (codepoints.nextCodepointSlice()) |slice| {
        var units: [2]u16 = undefined;
        for (units[0..try std.unicode.utf8ToUtf16Le(&units, slice)]) |unit| {
            var unit_bytes: [2]u8 = undefined;
            std.mem.writeInt(u16, &unit_bytes, std.mem.littleToNative(u16, unit), endian);
            try writer.print("{X}", .{&unit_bytes});
        }
    }
}

fn fileEncoding(space: Workspace, database: []const u8) !?azito.header.TextEncoding {
    var opened: Opened = undefined;
    try opened.open(space, database);
    defer opened.deinit();
    return opened.header.text_encoding;
}

/// Compares the five values of every row. Lets sqlite3 open the database even if it has statements that sqlite3 cannot read.
fn expectSameRows(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, database: []const u8, schema: Schema, log: *Io.Writer) !void {
    const encoding = try fileEncoding(space, database);
    var actual: Io.Writer.Allocating = .init(arena);
    const writer = &actual.writer;
    for (schema.entries) |entry| {
        for ([_][]const u8{ @tagName(entry.object), entry.name, entry.table_name }) |value| {
            try writeHex(writer, value, encoding);
            try writer.writeByte('|');
        }
        try writer.print("{d}|", .{entry.root_page});
        if (entry.sql) |sql| try writeHex(writer, sql, encoding) else try writer.writeAll("null");
        try writer.writeByte('\n');
    }
    const expected = try runScript(arena, space, sqlite3, database, allow_schema_changes ++
        \\SELECT hex(type), hex(name), hex(tbl_name), rootpage, iif(sql IS NULL, 'null', hex(sql)) FROM sqlite_schema ORDER BY rowid;
    , log);
    try dump.compare(expected, actual.written(), log);
}

/// Compares the names and the declared types of the columns of every table with `PRAGMA table_xinfo`. Returns how many columns it looked at.
fn expectSameColumns(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, database: []const u8, schema: Schema, log: *Io.Writer) !usize {
    const encoding = try fileEncoding(space, database);
    var actual: Io.Writer.Allocating = .init(arena);
    const writer = &actual.writer;
    var count: usize = 0;
    for (schema.entries) |entry| {
        const table = switch (entry.object) {
            .table => |table| table,
            .index, .view, .trigger => continue,
        };
        errdefer log.print("table: {s}\n", .{entry.sql orelse "null"}) catch {}; // Do not hide the original error.
        const columns = switch (table) {
            .definition => |definition| definition.columns,
            .virtual, .unreadable => return error.Unreadable,
        };
        for (columns, 0..) |column, i| {
            try writeHex(writer, entry.name, encoding);
            try writer.print("|{d}|", .{i});
            try writeHex(writer, column.name, encoding);
            try writer.writeByte('|');
            try writeHex(writer, column.declared_type orelse "", encoding);
            try writer.writeByte('\n');
            count += 1;
        }
    }
    const expected = try dump.query(arena, space, sqlite3, database,
        \\SELECT hex(m.name), c.cid, hex(c.name), hex(c.type) FROM sqlite_schema AS m, pragma_table_xinfo(m.name) AS c
        \\ WHERE m.type = 'table' ORDER BY m.rowid, c.cid;
    , log);
    try dump.compare(expected, actual.written(), log);
    return count;
}

/// An integer, a real, text that is a number, ordinary text and a blob.
const samples = [_][]const u8{ "5", "1.5", "'12'", "'word'", "x'31'" };

/// What `typeof` answers after `samples` are inserted.
fn storedTypes(affinity: Affinity) [samples.len][]const u8 {
    return switch (affinity) {
        .integer, .numeric => .{ "integer", "real", "integer", "text", "blob" },
        .text => .{ "text", "text", "text", "text", "blob" },
        .blob => .{ "integer", "real", "text", "text", "blob" },
        .real => .{ "real", "real", "real", "text", "blob" },
    };
}

/// The type that `CREATE TABLE ... AS SELECT` makes from the affinity of the original column. `typeof` cannot tell INTEGER from NUMERIC.
fn copiedType(affinity: Affinity) []const u8 {
    return switch (affinity) {
        .integer => "INT",
        .text => "TEXT",
        .blob => "",
        .real => "REAL",
        .numeric => "NUM",
    };
}

/// Checks for every column of every table that inserted values get the type that its affinity gives.
/// The original tables have constraints, and generated columns take no values, so insert into copies that keep only the affinities.
fn expectSameAffinities(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, database: []const u8, schema: Schema, log: *Io.Writer) !void {
    var script: Io.Writer.Allocating = .init(arena);
    var expected: Io.Writer.Allocating = .init(arena);
    try script.writer.writeAll("PRAGMA temp_store = memory;\nBEGIN;\n");
    for (schema.entries, 0..) |entry, number| {
        const columns = switch (entry.object) {
            .table => |table| table.definition.columns,
            .index, .view, .trigger => continue,
        };
        try script.writer.print("CREATE TEMP TABLE copy{d} AS SELECT * FROM main.{s} WHERE 0;\n", .{ number, try dump.quoteName(arena, entry.name) });
        for (samples) |sample| {
            try script.writer.print("INSERT INTO copy{d} VALUES (", .{number});
            for (columns, 0..) |_, i| try script.writer.print("{s}{s}", .{ if (i == 0) "" else ", ", sample });
            try script.writer.writeAll(");\n");
        }
        // Some column names need quotes, so give the columns numbered names.
        try script.writer.writeAll("WITH v(");
        for (columns, 0..) |_, i| try script.writer.print("{s}c{d}", .{ if (i == 0) "" else ", ", i });
        try script.writer.print(") AS (SELECT * FROM copy{d}) SELECT {d}", .{ number, number });
        for (columns, 0..) |_, i| try script.writer.print(", typeof(c{d})", .{i});
        try script.writer.print(" FROM v;\nSELECT {d}, group_concat(type, ',') FROM pragma_table_xinfo('copy{d}');\n", .{ number, number });

        for (0..samples.len) |sample| {
            try expected.writer.print("{d}", .{number});
            for (columns) |column| try expected.writer.print("|{s}", .{storedTypes(column.affinity)[sample]});
            try expected.writer.writeByte('\n');
        }
        try expected.writer.print("{d}|", .{number});
        for (columns, 0..) |column, i| try expected.writer.print("{s}{s}", .{ if (i == 0) "" else ",", copiedType(column.affinity) });
        try expected.writer.writeByte('\n');
    }
    try script.writer.writeAll("ROLLBACK;\n");
    try dump.compare(try runScript(arena, space, sqlite3, database, script.written(), log), expected.written(), log);
}

test "schema: every generated table has the columns and affinities of sqlite3" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            for (seeds, 0..) |seed, i| {
                var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                var log: Io.Writer.Allocating = .init(arena);
                errdefer std.debug.print("seed {d}: {s}\n", .{ seed, log.written() });

                var script: Io.Writer.Allocating = .init(arena);
                try script.writer.print("PRAGMA encoding = '{s}';\nBEGIN;\n", .{encodings[i % encodings.len]});
                for (try schema_gen.generate(arena, seed, statement_count)) |statement| try script.writer.print("{s};\n", .{statement.sql});
                try script.writer.writeAll("COMMIT;\n");
                const database = try std.fmt.allocPrint(arena, "{d}.db", .{seed});
                try create(arena, space, sqlite3, database, script.written(), &log.writer);

                const schema = try readSchema(space, database);
                defer schema.deinit();
                try expectSameRows(arena, space, sqlite3, database, schema, &log.writer);
                try testing.expect(try expectSameColumns(arena, space, sqlite3, database, schema, &log.writer) > 1000);
                try expectSameAffinities(arena, space, sqlite3, database, schema, &log.writer);
            }
        }
    }.run);
}

/// Ways to write columns that the seeds do not produce. Only those for which every version of sqlite3 gives the same answer are here.
/// The versions differ in when they remove an `ALWAYS` at the end from the type. Only the tests in `create_table.zig` look at where they differ.
const odd_columns = [_][]const u8{
    "a INT /* CHAR */ x /* y */, b /* z */ int--w\n, c VARCHAR /**/ ( /*,*/ 3 /*)*/ ) /* w */ NOT NULL",
    "a \"my\"\" type\" (3, -4.5), b 'INTEGER', c [text], d `real`, e \"\", f '' x, g [], h [a] [b], i 'a' int",
    "a [int] foo, b [char]blob, c '\"text\"', d \"[int]\", e [int]/*\"*/ c",
    "a INT GENERATED ALWAYS AS (1), b GENERATED ALWAYS AS (2), c \"x\" generated always AS (3), d varchar(3) generated always AS (4), z",
    "a generated, b generated always, c x generated, d x generated always int, e x always",
    "left, cross INT, indexed, natural full_text, \"\" int, 'str' ing, `q``x` text, [a\"b] ANY, if replace",
    "a DEFERRABLE, b NOT DEFERRABLE, c INITIALLY DEFERRED, d NULL, e int COLLATE nocase, f text AS (a)",
    "a DEFAULT x'2C29', b DEFAULT (1 != 2 || '),'), c DEFAULT -.5e-3, d DEFAULT 0x1F, e DEFAULT \"),\", f int(0x10), g int(+3, - 4)",
    "\xef\xbb\xbfa \xef\xbb\xbfint, b\xef\xbb\xbf int \xef\xbb\xbf real, c \x0bint, d\x0c\rtext, e$1 i$nt, 列 型, 🙂 \"🙂 real\"",
    "a INT, b TEXT, CONSTRAINT x UNIQUE (a, b), CHECK (a > 0) CONSTRAINT y PRIMARY KEY (b)",
    "a XINTX, b xCHARx, c Clob, d BLOBTEXT, e REALBLOB, f floa, g doub, h rea, i 'point', j charint, k floating",
};

test "schema: odd ways to write columns give the columns and affinities of sqlite3" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}\n", .{log.written()});
            var script: Io.Writer.Allocating = .init(arena);
            for (odd_columns, 0..) |columns, i| try script.writer.print("CREATE TABLE t{d}({s});\n", .{ i, columns });
            // Statements that sqlite3 makes, and statements that it rewrites.
            try script.writer.writeAll(
                \\CREATE TABLE copied AS SELECT * FROM t5;
                \\CREATE TABLE strict_any(a ANY, b any, c "ANY", d INT /*x*/, e INT GENERATED ALWAYS AS (1)) sTrict;
                \\CREATE TABLE IF NOT EXISTS main.changed(a, b INT, c);
                \\ALTER TABLE changed ADD COLUMN d VARCHAR(9) DEFAULT 'x';
                \\ALTER TABLE changed RENAME COLUMN a TO "new name";
                \\ALTER TABLE changed DROP COLUMN c;
                \\ALTER TABLE changed RENAME TO "renamed (";
                \\
            );
            try create(arena, space, sqlite3, "odd.db", script.written(), &log.writer);
            const schema = try readSchema(space, "odd.db");
            defer schema.deinit();
            try expectSameRows(arena, space, sqlite3, "odd.db", schema, &log.writer);
            _ = try expectSameColumns(arena, space, sqlite3, "odd.db", schema, &log.writer);
            try expectSameAffinities(arena, space, sqlite3, "odd.db", schema, &log.writer);
        }
    }.run);
}

test "schema: values put straight into a column are stored as its affinity says" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}\n", .{log.written()});

            var definitions: std.ArrayList([]const u8) = .empty;
            for (schema_gen.type_names) |type_name| try definitions.append(arena, try std.fmt.allocPrint(arena, "(c {s})", .{type_name.text}));
            try definitions.appendSlice(arena, &.{ "(c)", "(c '')", "(c ANY)", "(c ANY) STRICT" });
            var script: Io.Writer.Allocating = .init(arena);
            for (definitions.items, 0..) |definition, i| {
                try script.writer.print("CREATE TABLE t{d}{s};\n", .{ i, definition });
                for (samples) |sample| try script.writer.print("INSERT INTO t{d} VALUES ({s});\n", .{ i, sample });
            }
            try create(arena, space, sqlite3, "direct.db", script.written(), &log.writer);

            const schema = try readSchema(space, "direct.db");
            defer schema.deinit();
            try testing.expectEqual(definitions.items.len, schema.entries.len);
            for (schema.entries) |entry| {
                errdefer std.debug.print("table: {s}\n", .{entry.sql.?});
                const sql = try std.fmt.allocPrint(arena, "SELECT typeof(c) FROM {s} ORDER BY rowid;", .{entry.name});
                const stored = storedTypes(entry.object.table.definition.columns[0].affinity);
                const expected = try std.fmt.allocPrint(arena, "{s}\n", .{try std.mem.join(arena, "\n", &stored)});
                try dump.compare(try dump.query(arena, space, sqlite3, "direct.db", sql, &log.writer), expected, &log.writer);
            }
        }
    }.run);
}

/// Every word that sqlite3 knows as a keyword, and words whose meaning depends on the context.
const words =
    \\ABORT ACTION ADD AFTER ALL ALTER ALWAYS ANALYZE AND AS ASC ATTACH AUTOINCREMENT BEFORE BEGIN BETWEEN BY CASCADE CASE CAST
    \\CHECK COLLATE COLUMN COMMIT CONFLICT CONSTRAINT CREATE CROSS CURRENT CURRENT_DATE CURRENT_TIME CURRENT_TIMESTAMP DATABASE
    \\DEFAULT DEFERRABLE DEFERRED DELETE DESC DETACH DISTINCT DO DROP EACH ELSE END ESCAPE EXCEPT EXCLUDE EXCLUSIVE EXISTS EXPLAIN
    \\FAIL FILTER FIRST FOLLOWING FOR FOREIGN FROM FULL GENERATED GLOB GROUP GROUPS HAVING IF IGNORE IMMEDIATE IN INDEX INDEXED
    \\INITIALLY INNER INSERT INSTEAD INTERSECT INTO IS ISNULL JOIN KEY LAST LEFT LIKE LIMIT MATCH MATERIALIZED NATURAL NO NOT
    \\NOTHING NOTNULL NULL NULLS OF OFFSET ON OR ORDER OTHERS OUTER OVER PARTITION PLAN PRAGMA PRECEDING PRIMARY QUERY RAISE RANGE
    \\RECURSIVE REFERENCES REGEXP REINDEX RELEASE RENAME REPLACE RESTRICT RETURNING RIGHT ROLLBACK ROW ROWID ROWS SAVEPOINT SELECT
    \\SET STRICT TABLE TEMP TEMPORARY THEN TIES TO TRANSACTION TRIGGER UNBOUNDED UNION UNIQUE UPDATE USING VACUUM VALUES VIEW
    \\VIRTUAL WHEN WHERE WINDOW WITH WITHIN WITHOUT
;

test "schema: the same words as in sqlite3 can be names and types without quotes" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}\n", .{log.written()});

            // Go on even if some statements are refused, and look at the columns of the tables that were made.
            var script: Io.Writer.Allocating = .init(arena);
            try script.writer.writeAll(".bail off\n");
            var actual: Io.Writer.Allocating = .init(arena);
            var listed = std.mem.tokenizeAny(u8, words, " \n");
            var refused: usize = 0;
            while (listed.next()) |word| {
                for ([_][]const u8{ "name", "type", "after" }, [_][]const u8{ "", "a ", "a int(3) " }) |place, before| {
                    // Do not compare words that start a constraint where the type would be, because whether a constraint is valid is not checked.
                    // GENERATED starts a constraint only after a type with parentheses.
                    if (!std.mem.eql(u8, place, "name") and isConstraintStart(word)) continue;
                    if (std.mem.eql(u8, place, "after") and std.mem.eql(u8, word, "GENERATED")) continue;
                    const sql = try std.fmt.allocPrint(arena, "CREATE TABLE {s}_{s}({s}{s})", .{ place, word, before, word });
                    try script.writer.print("{s};\n", .{sql});
                    const definition = try azito.create_table.parse(arena, sql) orelse {
                        refused += 1;
                        continue;
                    };
                    const columns = definition.columns;
                    try testing.expectEqual(1, columns.len);
                    try actual.writer.print("{s}_{s}|{s}|{s}\n", .{ place, word, columns[0].name, columns[0].declared_type orelse "" });
                }
            }
            try testing.expect(refused > 100);
            try space.dir.writeFile(space.io, .{ .sub_path = "words.sql", .data = script.written() });
            const created = try sqlite3.run(space, "words.db", &.{".read words.sql"}, .{});
            created.deinit(space.gpa);

            const expected = try dump.query(arena, space, sqlite3, "words.db",
                \\SELECT m.name, c.name, c.type FROM sqlite_schema AS m, pragma_table_xinfo(m.name) AS c
                \\ WHERE m.type = 'table' ORDER BY m.rowid;
            , &log.writer);
            try dump.compare(expected, actual.written(), &log.writer);
        }

        fn isConstraintStart(word: []const u8) bool {
            for ([_][]const u8{
                "AS", "CHECK", "COLLATE", "CONSTRAINT", "DEFAULT", "DEFERRABLE", "NOT", "NULL", "PRIMARY", "REFERENCES", "UNIQUE",
            }) |start| if (std.mem.eql(u8, word, start)) return true;
            return false;
        }
    }.run);
}

/// A database with every kind of row, whose `sqlite_schema` takes several pages. Some of its statements are long enough to overflow.
fn everyKindScript(arena: Allocator, encoding: []const u8) ![]const u8 {
    const long_comment: [3000]u8 = @splat('x');
    var script: Io.Writer.Allocating = .init(arena);
    try script.writer.print("PRAGMA page_size = 512;\nPRAGMA encoding = '{s}';\n", .{encoding});
    try script.writer.writeAll(
        \\CREATE TABLE plain(a INTEGER PRIMARY KEY AUTOINCREMENT, b TEXT UNIQUE, "列 🙂" "型 🙂" DEFAULT 'é');
        \\CREATE INDEX "索引" ON plain("列 🙂") WHERE b IS NOT NULL;
        \\CREATE VIEW "ビュー" AS SELECT b, '🙂' FROM plain;
        \\CREATE TRIGGER "トリガー" AFTER INSERT ON plain BEGIN SELECT 'あ'; END;
        \\CREATE TABLE broken_quote(a INT);
        \\CREATE TABLE broken_byte(a INT);
        \\CREATE TABLE no_text(a INT);
        \\INSERT INTO plain(b) VALUES ('x'), ('y');
        \\ANALYZE;
        \\
    ++ allow_schema_changes ++
        \\CREATE TABLE IF NOT EXISTS sqlite_stat4(tbl, idx, neq, nlt, ndlt, sample);
        \\PRAGMA writable_schema = OFF;
        \\
    );
    try script.writer.print("CREATE TABLE long(a /* {s} */ INT, b);\n", .{&long_comment});
    for (0..40) |i| try script.writer.print("CREATE TABLE \"表{d}\"(a INT, \"列{d}\" TEXT);\n", .{ i, i });
    try script.writer.writeAll("DROP TABLE \"表3\";\nCREATE TABLE last(z REAL);\n");
    return script.written();
}

test "schema: every row is read in every encoding and broken statements hide only their own table" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            for (encodings) |encoding| {
                var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                var log: Io.Writer.Allocating = .init(arena);
                errdefer std.debug.print("{s}: {s}\n", .{ encoding, log.written() });
                const database = try std.fmt.allocPrint(arena, "{s}.db", .{encoding});
                try create(arena, space, sqlite3, database, try everyKindScript(arena, encoding), &log.writer);
                {
                    const schema = try readSchema(space, database);
                    defer schema.deinit();
                    try expectSameRows(arena, space, sqlite3, database, schema, &log.writer);
                    _ = try expectSameColumns(arena, space, sqlite3, database, schema, &log.writer);
                    try expectKinds(schema);
                }

                _ = try runScript(arena, space, sqlite3, database, allow_schema_changes ++
                    \\UPDATE sqlite_schema SET sql = 'CREATE TABLE broken_quote(a "INT)' WHERE name = 'broken_quote';
                    \\UPDATE sqlite_schema SET sql = 'CREATE TABLE broken_byte(a ^ INT)' WHERE name = 'broken_byte';
                    \\UPDATE sqlite_schema SET sql = NULL WHERE name = 'no_text';
                , &log.writer);
                // Check that these really are statements with which sqlite3 cannot open the database.
                var ignored: Io.Writer.Allocating = .init(arena);
                try testing.expectError(error.Sqlite3Failed, dump.query(arena, space, sqlite3, database, "SELECT * FROM plain;", &ignored.writer));

                const schema = try readSchema(space, database);
                defer schema.deinit();
                try expectSameRows(arena, space, sqlite3, database, schema, &log.writer);
                var unreadable: usize = 0;
                for (schema.entries) |entry| {
                    if (entry.object != .table) continue;
                    errdefer std.debug.print("table: {s}\n", .{entry.name});
                    const is_broken = std.mem.startsWith(u8, entry.name, "broken_") or std.mem.eql(u8, entry.name, "no_text");
                    try testing.expectEqual(is_broken, entry.object.table == .unreadable);
                    unreadable += @intFromBool(is_broken);
                }
                try testing.expectEqual(3, unreadable);
            }
        }

        /// Checks that the rows that the test means to try were really there.
        fn expectKinds(schema: Schema) !void {
            var kinds: std.EnumSet(std.meta.Tag(azito.schema.Object)) = .empty;
            var automatic: usize = 0;
            var internal: usize = 0;
            for (schema.entries) |entry| {
                kinds.insert(entry.object);
                automatic += @intFromBool(entry.sql == null);
                for ([_][]const u8{ "sqlite_sequence", "sqlite_stat1", "sqlite_stat4" }) |name| {
                    if (!std.mem.eql(u8, entry.name, name)) continue;
                    internal += 1;
                    try testing.expect(entry.object.table.definition.columns.len > 0);
                }
                switch (entry.object) {
                    .view, .trigger => try testing.expectEqual(0, entry.root_page),
                    .table, .index => try testing.expect(entry.root_page > 1),
                }
            }
            try testing.expect(kinds.eql(.full));
            try testing.expectEqual(1, automatic);
            try testing.expectEqual(3, internal);
        }
    }.run);
}

test "schema: a file whose encoding is zero is read as UTF-8 like sqlite3 reads it" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}\n", .{log.written()});
            try create(arena, space, sqlite3, "made.db", try everyKindScript(arena, "UTF-8"), &log.writer);
            const bytes = try space.dir.readFileAlloc(space.io, "made.db", arena, .limited(1024 * 1024));
            @memset(bytes[56..60], 0);
            try space.dir.writeFile(space.io, .{ .sub_path = "zero.db", .data = bytes });
            try testing.expectEqual(null, try fileEncoding(space, "zero.db"));

            const schema = try readSchema(space, "zero.db");
            defer schema.deinit();
            try expectSameRows(arena, space, sqlite3, "zero.db", schema, &log.writer);
            _ = try expectSameColumns(arena, space, sqlite3, "zero.db", schema, &log.writer);
            try testing.expectEqualStrings("UTF-8\n", try dump.query(arena, space, sqlite3, "zero.db", "PRAGMA encoding;", &log.writer));
        }
    }.run);
}

test "schema: every fixture has the rows, columns and affinities of sqlite3" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            for (try fixtures_tests.listFixtures(arena)) |fixture| {
                var log: Io.Writer.Allocating = .init(arena);
                errdefer std.debug.print("{s}: {s}\n", .{ fixture.name, log.written() });
                try space.dir.writeFile(space.io, .{ .sub_path = "copy.db", .data = try fixture.read(arena, "db") });
                const schema = try readSchema(space, "copy.db");
                defer schema.deinit();
                try expectSameRows(arena, space, sqlite3, "copy.db", schema, &log.writer);
                _ = try expectSameColumns(arena, space, sqlite3, "copy.db", schema, &log.writer);
                try expectSameAffinities(arena, space, sqlite3, "copy.db", schema, &log.writer);
            }
        }
    }.run);
}
