//! Tests of `schema_gen.zig`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const oracle = @import("sqlite3.zig");
const schema_gen = @import("schema_gen.zig");
const Workspace = @import("workspace.zig").Workspace;
const Form = schema_gen.Form;
const Style = schema_gen.Style;

const seeds = [_]u64{ 0, 1, 2, 3, std.math.maxInt(u64) };
const statement_count = 1000;

test "schema_gen: the same seed makes the same statements" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (seeds) |seed| {
        const first = try schema_gen.generate(arena.allocator(), seed, statement_count);
        const second = try schema_gen.generate(arena.allocator(), seed, statement_count);
        try testing.expectEqual(statement_count, first.len);
        try testing.expectEqual(first.len, second.len);
        for (first, second) |a, b| {
            try testing.expectEqualStrings(a.sql, b.sql);
            try testing.expect(a.forms.eql(b.forms));
        }
    }
}

test "schema_gen: different seeds make different statements" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = try schema_gen.generate(arena.allocator(), 0, 1);
    const b = try schema_gen.generate(arena.allocator(), 1, 1);
    try testing.expect(!std.mem.eql(u8, a[0].sql, b[0].sql));
}

test "schema_gen: every style and form appears at least 10 times" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    comptime std.debug.assert(std.enums.values(Style).len == 12);
    for (seeds) |seed| {
        const statements = try schema_gen.generate(arena.allocator(), seed, statement_count);
        for (std.enums.values(Style)) |style| {
            var forms: std.EnumSet(Form) = .empty;
            for (std.enums.values(Form)) |form| {
                if (form.style() == style) forms.insert(form);
            }
            try expectAtLeast(10, countAny(statements, forms), seed, @tagName(style));
        }
        for (std.enums.values(Form)) |form| {
            try expectAtLeast(10, countAny(statements, .initOne(form)), seed, @tagName(form));
        }
    }
}

fn expectAtLeast(minimum: usize, actual: usize, seed: u64, name: []const u8) !void {
    if (actual >= minimum) return;
    std.debug.print("seed {d}: {s} appears {d} times\n", .{ seed, name, actual });
    return error.TooFew;
}

/// How many statements have at least one of `forms`.
fn countAny(statements: []const schema_gen.Statement, forms: std.EnumSet(Form)) usize {
    var count: usize = 0;
    for (statements) |statement| {
        if (!statement.forms.intersectWith(forms).eql(.empty)) count += 1;
    }
    return count;
}

test "schema_gen: sqlite3 accepts every statement and agrees on the forms" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            for (seeds) |seed| try expectAccepted(arena.allocator(), space, sqlite3, seed);
        }
    }.run);
}

/// Queries that make sqlite3 count. The answer is the same as the number of statements that have at least one of `forms`.
const counts = [_]struct { forms: []const Form, sql: []const u8 }{
    .{ .forms = &.{.strict}, .sql = "SELECT count(*) FROM pragma_table_list WHERE schema = 'main' AND strict" },
    .{ .forms = &.{.without_rowid}, .sql = "SELECT count(*) FROM pragma_table_list WHERE schema = 'main' AND wr" },
    .{ .forms = &.{.autoincrement}, .sql = "SELECT count(*) FROM made WHERE sql LIKE '%AUTOINCREMENT%'" },
    .{ .forms = &.{.default}, .sql = "SELECT count(DISTINCT m.name) FROM made m, pragma_table_xinfo(m.name) c WHERE m.type = 'table' AND c.dflt_value IS NOT NULL" },
    .{ .forms = &.{.generated}, .sql = "SELECT count(DISTINCT m.name) FROM made m, pragma_table_xinfo(m.name) c WHERE m.type = 'table' AND c.hidden IN (2, 3)" },
    .{ .forms = &.{ .foreign_key, .references }, .sql = "SELECT count(DISTINCT m.name) FROM made m, pragma_foreign_key_list(m.name) WHERE m.type = 'table'" },
    .{ .forms = &.{.partial_index}, .sql = "SELECT count(*) FROM made m, pragma_index_list(m.name) i WHERE m.type = 'table' AND i.partial" },
    .{ .forms = &.{.expression_index}, .sql = "SELECT count(DISTINCT m.name) FROM made m, pragma_index_xinfo(m.name) c WHERE m.type = 'index' AND c.cid = -2" },
};

fn expectAccepted(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, seed: u64) !void {
    const statements = try schema_gen.generate(arena, seed, statement_count);

    // As an argument, a `--` at the start of a statement would look like an option, so have sqlite3 read them from a file.
    var script: std.ArrayList(u8) = .empty;
    var expected: std.ArrayList(u8) = .empty;
    try script.appendSlice(arena, "BEGIN;\n");
    for (statements) |statement| try script.print(arena, "{s};\n", .{statement.sql});
    try script.appendSlice(arena, "COMMIT;\n" ++
        "CREATE TEMP VIEW made AS SELECT * FROM main.sqlite_schema WHERE sql IS NOT NULL AND name <> 'sqlite_sequence';\n" ++
        "SELECT count(*) FROM made;\n");
    try expected.print(arena, "{d}\n", .{statements.len});
    for (counts) |count| {
        try script.print(arena, "{s};\n", .{count.sql});
        var forms: std.EnumSet(Form) = .empty;
        for (count.forms) |form| forms.insert(form);
        try expected.print(arena, "{d}\n", .{countAny(statements, forms)});
    }

    const script_name = try std.fmt.allocPrint(arena, "{d}.sql", .{seed});
    try space.dir.writeFile(space.io, .{ .sub_path = script_name, .data = script.items });
    const database = try std.fmt.allocPrint(arena, "{d}.db", .{seed});
    const read = try std.fmt.allocPrint(arena, ".read {s}", .{script_name});
    try expectOutput(space, sqlite3, database, read, expected.items);
}

fn expectOutput(space: Workspace, sqlite3: oracle.Sqlite3, database: []const u8, command: []const u8, expected: []const u8) !void {
    const result = try sqlite3.run(space, database, &.{command}, .{});
    defer result.deinit(space.gpa);
    if (!result.term.success() or result.stderr.len > 0) {
        std.debug.print("{s}: {f}: {s}\n", .{ database, result.term, result.stderr });
        return error.Sqlite3Failed;
    }
    try testing.expectEqualStrings(expected, result.stdout);
}

test "schema_gen: sqlite3 agrees on which primary keys are the rowid" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            for (seeds) |seed| {
                const statements = try schema_gen.generate(arena, seed, statement_count);
                var script: std.ArrayList(u8) = .empty;
                var expected: std.ArrayList(u8) = .empty;
                try script.appendSlice(arena, "BEGIN;\n");
                for (statements, 1..) |statement, number| {
                    try script.print(arena, "{s};\n", .{statement.sql});
                    if (statement.forms.contains(.without_rowid)) continue;
                    const alias = statement.forms.contains(.integer_primary_key) or statement.forms.contains(.integer_table_primary_key);
                    const desc = statement.forms.contains(.integer_primary_key_desc);
                    if (alias or desc) try expected.print(arena, "{d}|{s}\n", .{ number, if (alias) "rowid" else "index" });
                }
                // Lists the tables that have a primary key of one INTEGER column, in the order of the statement numbers. If the key is an alias of the rowid, it gets no index.
                try script.appendSlice(arena, "COMMIT;\n" ++
                    \\SELECT m.number, iif(EXISTS (SELECT 1 FROM pragma_index_list(m.name) WHERE origin = 'pk'), 'index', 'rowid')
                    \\FROM (SELECT row_number() OVER (ORDER BY rowid) AS number, * FROM sqlite_schema
                    \\      WHERE sql IS NOT NULL AND name <> 'sqlite_sequence') m
                    \\JOIN pragma_table_list l ON l.schema = 'main' AND l.name = m.name AND l.type = 'table' AND NOT l.wr
                    \\WHERE (SELECT group_concat(upper(type)) FROM pragma_table_xinfo(m.name) WHERE pk > 0) = 'INTEGER'
                    \\ORDER BY m.number;
                    \\
                );
                const script_name = try std.fmt.allocPrint(arena, "{d}.sql", .{seed});
                try space.dir.writeFile(space.io, .{ .sub_path = script_name, .data = script.items });
                const database = try std.fmt.allocPrint(arena, "{d}.db", .{seed});
                try expectOutput(space, sqlite3, database, try std.fmt.allocPrint(arena, ".read {s}", .{script_name}), expected.items);
            }
        }
    }.run);
}

test "schema_gen: type names have the affinity they claim" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            for (schema_gen.type_names) |type_name| {
                const sql = try std.fmt.allocPrint(
                    arena.allocator(),
                    "SELECT typeof(CAST('1.5' AS {0s})), typeof(CAST('1' AS {0s}));",
                    .{type_name.text},
                );
                try expectOutput(space, sqlite3, "types.db", sql, switch (type_name.form) {
                    .type_integer => "integer|integer\n",
                    .type_text => "text|text\n",
                    .type_blob => "blob|blob\n",
                    .type_real => "real|real\n",
                    .type_numeric => "real|integer\n",
                    else => unreachable,
                });
            }
        }
    }.run);
}
