//! Tests that compare the primary keys, defaults, record layouts, marks and indexes that `azito.schema` reads with the answers of the real sqlite3.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;
const azito = @import("azito");
const dump = @import("dump.zig");
const oracle = @import("sqlite3.zig");
const schema_gen = @import("schema_gen.zig");
const schema_tests = @import("schema_tests.zig");
const Definition = azito.create_table.Definition;
const Index = azito.table_index.Index;
const Workspace = @import("workspace.zig").Workspace;

const Table = struct {
    name: []const u8,
    definition: Definition,
    indexes: []const Index,
};

/// One database and the tables read from it.
const Subject = struct {
    arena: Allocator,
    space: Workspace,
    sqlite3: oracle.Sqlite3,
    database: []const u8,
    tables: []const Table,
    log: *Io.Writer,

    /// Makes a UTF-8 `database` with `script`, and reads its tables except `sqlite_sequence`, in the order they were created.
    fn create(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, database: []const u8, script: []const u8, log: *Io.Writer) !Subject {
        try schema_tests.create(arena, space, sqlite3, database, script, log);
        return read(arena, space, sqlite3, database, log);
    }

    /// Reads the tables of a `database` that is there already.
    fn read(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, database: []const u8, log: *Io.Writer) !Subject {
        // `arena` owns this during the comparison.
        const schema = try schema_tests.readSchema(.{ .gpa = arena, .io = space.io, .dir = space.dir }, database);
        var tables: std.ArrayList(Table) = .empty;
        for (schema.entries) |entry| {
            if (entry.object != .table or std.mem.eql(u8, entry.name, "sqlite_sequence")) continue;
            errdefer log.print("table: {s}\n", .{entry.sql orelse "null"}) catch {}; // Do not hide the original error.
            switch (entry.object.table) {
                .definition => |definition| try tables.append(arena, .{ .name = entry.name, .definition = definition, .indexes = entry.indexes }),
                .virtual, .unreadable => return error.Unreadable,
            }
        }
        return .{ .arena = arena, .space = space, .sqlite3 = sqlite3, .database = database, .tables = tables.items, .log = log };
    }

    fn query(self: Subject, sql: []const u8) ![]const u8 {
        return schema_tests.runScript(self.arena, self.space, self.sqlite3, self.database, sql, self.log);
    }

    /// Compares all the answers. `expectSameRecords` changes the file, so it runs last.
    fn expectSame(self: Subject) !void {
        try self.expectSameKeys();
        try self.expectSameMarks();
        try self.expectSameDefaults();
        try self.expectSameKeyRecords();
        try self.expectSameRecords();
    }

    /// Compares `NOT NULL`, the order of the primary key, generated columns and whether there is a `DEFAULT` with `PRAGMA table_xinfo`.
    fn expectSameKeys(self: Subject) !void {
        var actual: Io.Writer.Allocating = .init(self.arena);
        for (self.tables) |table| {
            for (table.definition.columns, 0..) |column, i| {
                const key_position = if (std.mem.findScalar(usize, table.definition.primary_key, i)) |at| at + 1 else 0;
                const hidden: u8 = switch (column.generated) {
                    .no => 0,
                    .virtual => 2,
                    .stored => 3,
                };
                try actual.writer.print("{X}|{d}|{d}|{d}|{d}|{d}\n", .{ table.name, i, @intFromBool(column.not_null), key_position, hidden, @intFromBool(column.default != null) });
            }
        }
        const expected = try self.query(
            \\SELECT hex(m.name), c.cid, c."notnull", c.pk, c.hidden, c.dflt_value IS NOT NULL
            \\ FROM sqlite_schema AS m, pragma_table_xinfo(m.name) AS c
            \\ WHERE m.type = 'table' AND m.name <> 'sqlite_sequence' ORDER BY m.rowid, c.cid;
        );
        try dump.compare(expected, actual.written(), self.log);
    }

    /// The marks of each table that sqlite3 can be asked about.
    fn expectSameMarks(self: Subject) !void {
        var actual: Io.Writer.Allocating = .init(self.arena);
        for (self.tables) |table| {
            const definition = table.definition;
            try actual.writer.print("{X}|{d}|{d}|{d}|{d}\n", .{
                table.name,
                @intFromBool(definition.without_rowid),
                @intFromBool(definition.strict),
                @intFromBool(definition.has_foreign_key),
                @intFromBool(definition.hasGenerated()),
            });
        }
        const expected = try self.query(
            \\SELECT hex(m.name), l.wr, l.strict, EXISTS (SELECT 1 FROM pragma_foreign_key_list(m.name)),
            \\  EXISTS (SELECT 1 FROM pragma_table_xinfo(m.name) WHERE hidden IN (2, 3))
            \\ FROM sqlite_schema AS m, pragma_table_list(m.name) AS l
            \\ WHERE m.type = 'table' AND m.name <> 'sqlite_sequence' AND l.schema = 'main' ORDER BY m.rowid;
        );
        try dump.compare(expected, actual.written(), self.log);
    }

    /// The text of `dflt_value` in `PRAGMA table_xinfo`. Lists only columns with a `DEFAULT`, in the order of tables and columns.
    fn defaultTexts(self: Subject) ![]const []const u8 {
        const listed = try self.query(
            \\SELECT hex(c.dflt_value) FROM sqlite_schema AS m, pragma_table_xinfo(m.name) AS c
            \\ WHERE m.type = 'table' AND c.dflt_value IS NOT NULL ORDER BY m.rowid, c.cid;
        );
        var texts: std.ArrayList([]const u8) = .empty;
        var lines = std.mem.tokenizeAny(u8, listed, "\r\n");
        while (lines.next()) |hex| try texts.append(self.arena, try std.fmt.hexToBytes(try self.arena.alloc(u8, hex.len / 2), hex));
        return texts.items;
    }

    /// What azito read, in the same order as `defaultTexts`.
    fn defaults(self: Subject) ![]const azito.create_table.Default {
        var all: std.ArrayList(azito.create_table.Default) = .empty;
        for (self.tables) |table| {
            for (table.definition.columns) |column| if (column.default) |default| try all.append(self.arena, default);
        }
        return all.items;
    }

    /// Compares the constant defaults with the values that sqlite3 puts into a column without a type whose default is the text of `dflt_value`.
    fn expectSameDefaults(self: Subject) !void {
        const texts = try self.defaultTexts();
        const all = try self.defaults();
        try testing.expectEqual(texts.len, all.len);
        var script: Io.Writer.Allocating = .init(self.arena);
        var actual: Io.Writer.Allocating = .init(self.arena);
        try script.writer.writeAll("BEGIN;\n");
        for (texts, all, 0..) |text, default, i| {
            const value = switch (default) {
                .value => |value| value,
                .expression => continue,
            };
            try script.writer.print("CREATE TABLE d{0d}(c DEFAULT {1s});\nINSERT INTO d{0d} DEFAULT VALUES;\nSELECT {0d}, ", .{ i, text });
            try dump.writeValueSql(&script.writer, "c");
            try script.writer.print(" FROM d{d};\n", .{i});
            try actual.writer.print("{d}|", .{i});
            switch (value) {
                .null => try actual.writer.writeAll("null\n"),
                .integer => |integer| try actual.writer.print("integer:{d}\n", .{integer}),
                .real => |real| try actual.writer.print("real:{X:0>16}\n", .{@as(u64, @bitCast(real))}),
                .text => |bytes| try actual.writer.print("text:{X}\n", .{bytes}),
                .blob => |bytes| try actual.writer.print("blob:{X}\n", .{bytes}),
            }
        }
        try script.writer.writeAll("ROLLBACK;\n");
        try self.space.dir.writeFile(self.space.io, .{ .sub_path = "defaults.db", .data = "" });
        const expected = try schema_tests.runScript(self.arena, self.space, self.sqlite3, "defaults.db", script.written(), self.log);
        try dump.compare(expected, actual.written(), self.log);
    }

    /// Compares the order of the values in the rows of `WITHOUT ROWID` tables with that of the primary key index.
    fn expectSameKeyRecords(self: Subject) !void {
        var actual: Io.Writer.Allocating = .init(self.arena);
        for (self.tables) |table| {
            if (!table.definition.without_rowid) continue;
            for (table.definition.record_columns, 0..) |column, i| try actual.writer.print("{X}|{d}|{d}\n", .{ table.name, i, column });
        }
        const expected = try self.query(
            \\SELECT hex(m.name), x.seqno, x.cid
            \\ FROM sqlite_schema AS m, pragma_table_list(m.name) AS l, pragma_index_list(m.name) AS i, pragma_index_xinfo(i.name) AS x
            \\ WHERE m.type = 'table' AND l.schema = 'main' AND l.wr AND i.origin = 'pk' ORDER BY m.rowid, x.seqno;
        );
        try dump.compare(expected, actual.written(), self.log);
    }

    /// Compares the columns, collations, sort orders and root page of every index with `PRAGMA index_xinfo` and `sqlite_schema`.
    /// An index can be used if it has no `WHERE` and no expression, so use this only with built-in collations.
    fn expectSameIndexes(self: Subject) !void {
        var actual: Io.Writer.Allocating = .init(self.arena);
        for (self.tables) |table| {
            for (table.indexes) |index| {
                for (try index.columns(self.arena), 0..) |column, i| {
                    const source: i64 = switch (column.source) {
                        .column => |at| @intCast(at),
                        .rowid => -1,
                        .expression => -2,
                    };
                    try actual.writer.print("{X}|{X}|{d}|{d}|{d}|{s}|{d}|{d}|{d}\n", .{
                        table.name,
                        index.name,
                        i,
                        source,
                        @intFromBool(column.is_descending),
                        try std.ascii.allocUpperString(self.arena, column.collation),
                        @intFromBool(i < index.key.len),
                        index.root_page,
                        @intFromBool(index.is_usable),
                    });
                }
            }
        }
        // Only the primary key of a `WITHOUT ROWID` table has no row of its own. Its root is that of the table.
        const expected = try self.query(
            \\SELECT hex(m.name), hex(i.name), x.seqno, x.cid, x."desc", upper(x.coll), x."key", coalesce(s.rootpage, m.rootpage),
            \\  NOT i.partial AND NOT EXISTS (SELECT 1 FROM pragma_index_xinfo(i.name) WHERE cid = -2)
            \\ FROM sqlite_schema AS m JOIN pragma_index_list(m.name) AS i JOIN pragma_index_xinfo(i.name) AS x
            \\ LEFT JOIN sqlite_schema AS s ON s.type = 'index' AND s.name = i.name
            \\ WHERE m.type = 'table' ORDER BY m.rowid, s.rowid, x.seqno;
        );
        try dump.compare(expected, actual.written(), self.log);
    }

    /// For every table with a rowid, compares whether the primary key column satisfies `rowid = that column`, and which value of the record is read as which column.
    /// To avoid having to make rows that satisfy the constraints, points the root of every table at the page of the same one-row table.
    fn expectSameRecords(self: Subject) !void {
        const rowid = 7;
        const first_value = 100;
        const value_count = 40;
        var setup: Io.Writer.Allocating = .init(self.arena);
        try setup.writer.writeAll("CREATE TABLE one_row(c0");
        for (1..value_count) |i| try setup.writer.print(", c{d}", .{i});
        try setup.writer.writeAll(");\nINSERT INTO one_row(rowid");
        for (0..value_count) |i| try setup.writer.print(", c{d}", .{i});
        try setup.writer.print(") VALUES ({d}", .{rowid});
        for (0..value_count) |i| try setup.writer.print(", {d}", .{first_value + i});
        try setup.writer.writeAll(");\n" ++ schema_tests.allow_schema_changes ++
            \\CREATE TEMP TABLE moved AS SELECT name FROM pragma_table_list
            \\ WHERE schema = 'main' AND type = 'table' AND NOT wr AND name NOT LIKE 'sqlite\_%' ESCAPE '\';
            \\UPDATE sqlite_schema SET rootpage = (SELECT rootpage FROM sqlite_schema WHERE name = 'one_row')
            \\ WHERE type = 'table' AND name IN (SELECT name FROM moved);
            \\
        );
        _ = try self.query(setup.written());

        var script: Io.Writer.Allocating = .init(self.arena);
        var expected: Io.Writer.Allocating = .init(self.arena);
        for (self.tables, 0..) |table, number| {
            const definition = table.definition;
            // A table without a rowid has no alias either. `expectSameMarks` compares which tables sqlite3 sees that way.
            if (definition.without_rowid) {
                try testing.expectEqual(null, definition.rowid_alias);
                continue;
            }
            try script.writer.print("SELECT {d}", .{number});
            try expected.writer.print("{d}", .{number});
            for (definition.primary_key) |column| {
                try script.writer.print(", rowid = {s}", .{try dump.quoteName(self.arena, definition.columns[column].name)});
                try expected.writer.print("|{d}", .{@intFromBool(definition.rowid_alias == column)});
            }
            for (definition.record_columns, 0..) |column, i| {
                try script.writer.print(", CAST({s} AS INTEGER)", .{try dump.quoteName(self.arena, definition.columns[column].name)});
                try expected.writer.print("|{d}", .{if (definition.rowid_alias == column) rowid else first_value + i});
            }
            // The indexes did not get the row, so do not let sqlite3 use them.
            try script.writer.print(" FROM {s} NOT INDEXED;\n", .{try dump.quoteName(self.arena, table.name)});
            try expected.writer.writeByte('\n');
        }
        try dump.compare(try self.query(script.written()), expected.written(), self.log);
    }
};

test "definition: every generated table has the keys, defaults, records and marks of sqlite3" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            for (schema_tests.seeds) |seed| {
                var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                var log: Io.Writer.Allocating = .init(arena);
                errdefer std.debug.print("seed {d}: {s}\n", .{ seed, log.written() });

                const statements = try schema_gen.generate(arena, seed, schema_tests.statement_count);
                var script: Io.Writer.Allocating = .init(arena);
                try script.writer.writeAll("BEGIN;\n");
                for (statements) |statement| try script.writer.print("{s};\n", .{statement.sql});
                try script.writer.writeAll("COMMIT;\n");
                const database = try std.fmt.allocPrint(arena, "{d}.db", .{seed});
                const subject: Subject = try .create(arena, space, sqlite3, database, script.written(), &log.writer);
                try expectForms(statements, subject.tables);
                try expectDefaultKinds(subject);
                try subject.expectSame();
            }
        }

        /// A mark is set only when that way of writing appears in the statement that was made.
        fn expectForms(statements: []const schema_gen.Statement, tables: []const Table) !void {
            var next: usize = 0;
            for (statements) |statement| {
                errdefer std.debug.print("statement: {s}\n", .{statement.sql});
                if (!try isTable(statement.sql)) continue;
                const definition = tables[next].definition;
                next += 1;
                const forms = statement.forms;
                try testing.expectEqual(forms.contains(.check), definition.has_check);
                try testing.expectEqual(forms.contains(.foreign_key) or forms.contains(.references), definition.has_foreign_key);
                try testing.expectEqual(forms.contains(.generated), definition.hasGenerated());
                try testing.expectEqual(forms.contains(.strict), definition.strict);
                try testing.expectEqual(forms.contains(.without_rowid), definition.without_rowid);
                try testing.expectEqual(forms.contains(.autoincrement), definition.autoincrement);
                try testing.expect(!azito.create_table.isVirtual(statement.sql));
            }
            try testing.expectEqual(tables.len, next);
        }

        /// The generator makes only `CREATE INDEX` besides `CREATE TABLE`.
        fn isTable(sql: []const u8) !bool {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            return try azito.create_table.parse(arena_state.allocator(), sql) != null;
        }

        /// A value without parentheses is a constant, except for `CURRENT_TIME` and the like. All others are only marked as expressions.
        fn expectDefaultKinds(subject: Subject) !void {
            var values: usize = 0;
            var expressions: usize = 0;
            for (try subject.defaultTexts(), try subject.defaults()) |text, default| {
                errdefer std.debug.print("default: {s}\n", .{text});
                switch (default) {
                    .value => values += 1,
                    .expression => expressions += 1,
                }
                // `DEFAULT NULL` and `DEFAULT (NULL)` have the same text in `dflt_value`.
                if (std.mem.eql(u8, text, "NULL")) continue;
                const is_literal = for (schema_gen.default_literals) |literal| {
                    if (std.mem.eql(u8, text, literal)) break !std.ascii.startsWithIgnoreCase(text, "CURRENT_");
                } else false;
                try testing.expectEqual(is_literal, default == .value);
            }
            try testing.expect(values > 100);
            try testing.expect(expressions > 50);
        }
    }.run);
}

/// What follows the `(`, for ways of writing that the seeds do not produce.
const odd_definitions = [_][]const u8{
    // Some that are an alias of the rowid, and some that are not.
    "a INTEGER PRIMARY KEY, b)",
    "b, a INTEGER PRIMARY KEY ASC ON CONFLICT FAIL AUTOINCREMENT)",
    "a INTEGER PRIMARY KEY DESC, b)",
    "a INTEGER PRIMARY KEY DESC, b TEXT) STRICT",
    "b, a INTEGER, PRIMARY KEY(a DESC))",
    "b, a INTEGER, PRIMARY KEY(((A) COLLATE nocase) COLLATE binary DESC AUTOINCREMENT) ON CONFLICT ABORT)",
    "b, a \"integer\", PRIMARY KEY('a'))",
    "a \"INTEGER\" [x] PRIMARY KEY, b)",
    "a INT PRIMARY KEY, b)",
    "a BIGINT, b, PRIMARY KEY(a))",
    "a INTEGER(4) PRIMARY KEY, b)",
    "a INTEGER, b, PRIMARY KEY(a, a))",
    "a INTEGER /* x */ PRIMARY KEY, b)",
    "v AS (b) VIRTUAL, a INTEGER, w AS (b) STORED, x INT AS (b), b, CONSTRAINT k PRIMARY KEY(a))",
    // Repeated columns in the primary key, and the order of the values in a row.
    "a, b, c, PRIMARY KEY(b, b, a))",
    "a, b, c, PRIMARY KEY(b, B COLLATE binary, a, b)) WITHOUT ROWID",
    "a, b, c, PRIMARY KEY(c, b, c COLLATE nocase, b COLLATE \"NOCASE\")) WITHOUT ROWID",
    "a COLLATE rtrim COLLATE nocase, b, PRIMARY KEY(b, a, a COLLATE NOCASE, a COLLATE rtrim)) WITHOUT ROWID",
    "a INT, v INT AS (a), b TEXT, w INT GENERATED ALWAYS AS (a) STORED, PRIMARY KEY(b)) , STRICT, WITHOUT ROWID",
    "a INTEGER PRIMARY KEY DESC, b) WITHOUT ROWID",
    "a, b PRIMARY KEY COLLATE nocase) WITHOUT ROWID",
    // NOT NULL and other constraints.
    "a NOT NULL NULL, b NULL ON CONFLICT ABORT, c NOT NULL ON CONFLICT REPLACE DEFAULT 1 DEFAULT 2, d CONSTRAINT x NOT NULL CONSTRAINT y)",
    "a NOT DEFERRABLE INITIALLY IMMEDIATE NOT NULL, b DEFERRABLE, c UNIQUE ON CONFLICT IGNORE NOT NULL)",
    "a REFERENCES u MATCH strict ON DELETE SET DEFAULT ON UPDATE SET NULL NOT NULL DEFAULT 4)",
    "a REFERENCES u(a) ON INSERT CASCADE ON UPDATE NO ACTION NOT DEFERRABLE INITIALLY DEFERRED, b DEFAULT 3)",
    "a, b, FOREIGN KEY(a, b) REFERENCES u(x, y) ON DELETE RESTRICT NOT DEFERRABLE CHECK (a) ON CONFLICT IGNORE UNIQUE(a) CONSTRAINT z)",
    // Defaults.
    "a DEFAULT NULL, b DEFAULT + /* x */ 007, c DEFAULT - 5, d DEFAULT -0.0, e DEFAULT 1., f DEFAULT 1.E+2, g DEFAULT -0, h DEFAULT indexed)",
    "a DEFAULT 9223372036854775807, b DEFAULT 9223372036854775808, c DEFAULT -9223372036854775808, d DEFAULT -9223372036854775809)",
    "a DEFAULT 0x7fffffffffffffff, b DEFAULT 0X8000000000000000, c DEFAULT -0x1F, d DEFAULT 0x0000000000000000000A)",
    "a DEFAULT 1e999, b DEFAULT -1e999, c DEFAULT 5e-324, d DEFAULT 1.7976931348623157e308, e DEFAULT 0.1, f DEFAULT 123456789012345678901234567890)",
    "a DEFAULT tRuE, b DEFAULT false NOT NULL, c DEFAULT \"true\", d DEFAULT [false], e DEFAULT `x``y`, f DEFAULT 列, g DEFAULT \"current_time\")",
    "a DEFAULT -NULL, b DEFAULT -current_time, c DEFAULT -x'31', d DEFAULT (5), e DEFAULT +'5', f DEFAULT ( 'a' ), g DEFAULT -0x8000000000000000)",
    // Names and text that look like marks.
    "strict, \"CHECK (a)\" /* STRICT */, generated DEFAULT 'REFERENCES u', virtual CONSTRAINT strict DEFAULT generated) -- STRICT",
};

test "definition: odd ways to write constraints give the keys, defaults, records and marks of sqlite3" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}\n", .{log.written()});
            var script: Io.Writer.Allocating = .init(arena);
            for (odd_definitions, 0..) |rest, i| try script.writer.print("CREATE TABLE t{d}({s}\n;\n", .{ i, rest });
            // Statements that sqlite3 rewrites.
            try script.writer.writeAll(
                \\CREATE TABLE changed(a, b INTEGER, c, PRIMARY KEY(b));
                \\ALTER TABLE changed ADD COLUMN d NOT NULL DEFAULT 'x' REFERENCES u;
                \\ALTER TABLE changed RENAME COLUMN b TO "new name";
                \\ALTER TABLE changed DROP COLUMN a;
                \\
            );
            const subject: Subject = try .create(arena, space, sqlite3, "odd.db", script.written(), &log.writer);
            try testing.expectEqual(odd_definitions.len + 1, subject.tables.len);
            try subject.expectSame();
        }
    }.run);
}

test "definition: every column has the collation of sqlite3" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}\n", .{log.written()});
            var script: Io.Writer.Allocating = .init(arena);
            for (try schema_gen.generate(arena, 0, schema_tests.statement_count)) |statement| try script.writer.print("{s};\n", .{statement.sql});
            try script.writer.writeAll(
                \\CREATE TABLE odd(a COLLATE rtrim DEFAULT 'COLLATE binary' COLLATE "NoCase", b COLLATE [Rtrim] /* COLLATE nocase */ NOT NULL,
                \\ c DEFAULT ('a' COLLATE nocase), d AS (a COLLATE nocase), e AS (a) COLLATE 'nocase', PRIMARY KEY(c COLLATE nocase, a COLLATE binary));
                \\ALTER TABLE odd ADD COLUMN f COLLATE nocase;
                \\
            );
            const subject: Subject = try .create(arena, space, sqlite3, "collation.db", script.written(), &log.writer);

            // Only an index tells the collation of a column that it takes over.
            var indexes: Io.Writer.Allocating = .init(arena);
            var actual: Io.Writer.Allocating = .init(arena);
            var others: usize = 0;
            try indexes.writer.writeAll("BEGIN;\n");
            for (subject.tables, 0..) |table, number| {
                for (table.definition.columns, 0..) |column, i| {
                    try indexes.writer.print("CREATE INDEX \"collation {0d} {1d}\" ON {2s}({3s});\nSELECT {0d}, {1d}, upper(coll) FROM pragma_index_xinfo('collation {0d} {1d}') WHERE seqno = 0;\n", .{
                        number, i, try dump.quoteName(arena, table.name), try dump.quoteName(arena, column.name),
                    });
                    const collation = try std.ascii.allocUpperString(arena, column.collation);
                    if (!std.mem.eql(u8, collation, "BINARY")) others += 1;
                    try actual.writer.print("{d}|{d}|{s}\n", .{ number, i, collation });
                }
            }
            try indexes.writer.writeAll("ROLLBACK;\n");
            try dump.compare(try subject.query(indexes.written()), actual.written(), &log.writer);
            try testing.expect(others > 100);
        }
    }.run);
}

test "definition: every generated index has the columns, collations, sort orders and root of sqlite3" {
    try oracle.forEach(struct {
        /// How many indexes or columns of each kind the seeds made.
        const Counts = struct {
            usable: usize = 0,
            unusable: usize = 0,
            descending_keys: usize = 0,
            descending_tails: usize = 0,
            other_collations: usize = 0,
            /// The indexes that leave out a part of the primary key.
            shortened_tails: usize = 0,
        };

        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var counts: Counts = .{};
            for (schema_tests.seeds) |seed| {
                var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                var log: Io.Writer.Allocating = .init(arena);
                errdefer std.debug.print("seed {d}: {s}\n", .{ seed, log.written() });
                var script: Io.Writer.Allocating = .init(arena);
                try script.writer.writeAll("BEGIN;\n");
                for (try schema_gen.generate(arena, seed, schema_tests.statement_count)) |statement| try script.writer.print("{s};\n", .{statement.sql});
                try script.writer.writeAll("COMMIT;\n");
                const database = try std.fmt.allocPrint(arena, "{d}.db", .{seed});
                const subject: Subject = try .create(arena, space, sqlite3, database, script.written(), &log.writer);
                try subject.expectSameIndexes();
                try count(arena, subject.tables, &counts);
            }
            // Check that the seeds really make what this test means to compare.
            errdefer std.debug.print("{any}\n", .{counts});
            inline for (comptime std.meta.fieldNames(Counts)) |name| try testing.expect(@field(counts, name) >= 20);
        }

        fn count(arena: Allocator, tables: []const Table, counts: *Counts) !void {
            for (tables) |table| for (table.indexes) |index| {
                if (index.is_usable) counts.usable += 1 else counts.unusable += 1;
                const columns = try index.columns(arena);
                counts.shortened_tails += @intFromBool(columns.len < index.key.len + index.tail.len);
                for (columns, 0..) |column, i| {
                    counts.other_collations += @intFromBool(!std.ascii.eqlIgnoreCase(column.collation, "BINARY"));
                    if (!column.is_descending) continue;
                    if (i < index.key.len) counts.descending_keys += 1 else counts.descending_tails += 1;
                }
            };
        }
    }.run);
}

/// Statements that make indexes whose number, columns or sort orders are easy to get wrong.
const odd_indexes =
    \\CREATE TABLE u(id INTEGER PRIMARY KEY, b UNIQUE, c TEXT UNIQUE COLLATE NOCASE, UNIQUE(c), UNIQUE(c COLLATE BINARY, b DESC));
    \\CREATE TABLE d(id INTEGER PRIMARY KEY DESC, b UNIQUE);
    \\CREATE TABLE y(a, b, c UNIQUE, PRIMARY KEY(b DESC, a)) WITHOUT ROWID;
    \\CREATE INDEX y_c ON y(c);
    \\CREATE TABLE z(a COLLATE nocase, b, c, PRIMARY KEY(c, a)) WITHOUT ROWID;
    \\CREATE INDEX z_same ON z(b, a);
    \\CREATE INDEX z_other ON z(b, a COLLATE binary);
    \\CREATE INDEX z_repeated ON z(a DESC, a, a COLLATE rtrim);
    \\CREATE TABLE integer_last(a INTEGER PRIMARY KEY, b UNIQUE) WITHOUT ROWID;
    \\CREATE TABLE integer_first(a INTEGER PRIMARY KEY DESC, b UNIQUE) WITHOUT ROWID;
    \\CREATE TABLE lost_collation(a INTEGER COLLATE nocase, b UNIQUE, PRIMARY KEY(a COLLATE rtrim DESC), UNIQUE(b, a)) WITHOUT ROWID;
    \\CREATE TABLE kept_collation(a INT COLLATE nocase, b UNIQUE, PRIMARY KEY(a COLLATE rtrim DESC), UNIQUE(b, a)) WITHOUT ROWID;
    \\CREATE TABLE merged(a INT, b, UNIQUE(a), PRIMARY KEY(a DESC), UNIQUE(b)) WITHOUT ROWID;
    \\CREATE TABLE merged_integer(a INTEGER, b, UNIQUE(a DESC), PRIMARY KEY(a), UNIQUE(b)) WITHOUT ROWID;
    \\CREATE TABLE merged_rowid(a UNIQUE PRIMARY KEY DESC, b, UNIQUE(b, a), UNIQUE(b DESC, a), UNIQUE('b'), UNIQUE(("a") COLLATE nocase COLLATE rtrim));
    \\CREATE TABLE repeated(a, b, v AS (b), PRIMARY KEY(a, a, b DESC, a COLLATE nocase), UNIQUE(a, b), UNIQUE(b, b), UNIQUE(v)) WITHOUT ROWID;
    \\CREATE TABLE repeated_rowid(a, b, PRIMARY KEY(b, b, a), UNIQUE(b, a));
    \\CREATE TABLE alias(a INTEGER PRIMARY KEY UNIQUE, b, "current_time", UNIQUE(a DESC));
    \\CREATE TABLE last_collation(a UNIQUE COLLATE nocase UNIQUE COLLATE rtrim, UNIQUE(a), UNIQUE(a COLLATE nocase));
    \\CREATE INDEX text_name ON alias('b' COLLATE nocase);
    \\CREATE INDEX text_value ON alias('b' COLLATE nocase COLLATE rtrim);
    \\CREATE INDEX quoted_word ON alias(("current_time") DESC);
    \\CREATE INDEX outer_collation ON alias((b || 'x') COLLATE nocase);
    \\CREATE INDEX inner_collation ON alias(b || 'x' COLLATE nocase, -b COLLATE nocase, +b, (((b) COLLATE nocase)) DESC, a);
    \\CREATE INDEX IF NOT EXISTS main . /* ON x */ "ON d(id)" /* y */ ON /* z */ alias(b, b) /* WHERE */ ;
    \\CREATE UNIQUE INDEX partial ON alias(b) WHERE b > 0;
    \\CREATE TABLE before(a PRIMARY KEY, b UNIQUE);
    \\CREATE INDEX before_a ON before(a DESC);
    \\ALTER TABLE before RENAME TO "after_1";
    \\ALTER TABLE "after_1" RENAME COLUMN a TO "new, name";
    \\ALTER TABLE "after_1" ADD COLUMN c DEFAULT 5;
    \\CREATE INDEX after_c ON "after_1"(c, "new, name");
    \\
;

test "definition: odd ways to write indexes give the numbers, columns and sort orders of sqlite3" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}\n", .{log.written()});
            const subject: Subject = try .create(arena, space, sqlite3, "indexes.db", odd_indexes, &log.writer);
            try subject.expectSameIndexes();
            try testing.expect(countDescending(subject.tables) > 10);

            // The tables are empty, so the indexes are in order in a file of any schema format.
            const format_offset = 44;
            const bytes = try space.dir.readFileAlloc(space.io, "indexes.db", arena, .limited(1024 * 1024));
            try testing.expectEqual(4, std.mem.readInt(u32, bytes[format_offset..][0..4], .big));
            for (1..4) |format| {
                std.mem.writeInt(u32, bytes[format_offset..][0..4], @intCast(format), .big);
                const database = try std.fmt.allocPrint(arena, "format-{d}.db", .{format});
                try space.dir.writeFile(space.io, .{ .sub_path = database, .data = bytes });
                const old: Subject = try .read(arena, space, sqlite3, database, &log.writer);
                try old.expectSameIndexes();
                try testing.expectEqual(0, countDescending(old.tables));
            }
        }

        fn countDescending(tables: []const Table) usize {
            var count: usize = 0;
            for (tables) |table| for (table.indexes) |index| for (index.key) |column| {
                count += @intFromBool(column.is_descending);
            };
            return count;
        }
    }.run);
}

test "definition: only a virtual table is marked as virtual" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}\n", .{log.written()});
            try schema_tests.create(arena, space, sqlite3, "virtual.db",
                \\CREATE /* TABLE */ VIRTUAL TABLE "usage" USING dbstat;
                \\CREATE TABLE usage_content(id INTEGER PRIMARY KEY, c0);
                \\CREATE TABLE virtual(a DEFAULT 'CREATE VIRTUAL TABLE t USING m');
                \\CREATE TABLE "CREATE VIRTUAL TABLE"(a /* CREATE VIRTUAL TABLE */, virtual);
                \\CREATE VIEW v AS SELECT 'CREATE VIRTUAL TABLE';
            , &log.writer);
            const schema = try schema_tests.readSchema(space, "virtual.db");
            defer schema.deinit();
            var actual: Io.Writer.Allocating = .init(arena);
            for (schema.entries) |entry| {
                if (entry.object != .table) continue;
                try testing.expect(entry.object.table != .unreadable);
                try actual.writer.print("{s}|{d}\n", .{ entry.name, @intFromBool(entry.object.table == .virtual) });
            }
            const expected = try dump.query(arena, space, sqlite3, "virtual.db",
                \\SELECT m.name, l.type = 'virtual' FROM sqlite_schema AS m, pragma_table_list(m.name) AS l
                \\ WHERE m.type = 'table' AND l.schema = 'main' ORDER BY m.rowid;
            , &log.writer);
            try dump.compare(expected, actual.written(), &log.writer);
            try testing.expectEqual(4, std.mem.countScalar(u8, expected, '\n'));
        }
    }.run);
}
