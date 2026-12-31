//! Examples of how to use `azito`. They import it from outside, as another program would.

const std = @import("std");
const azito = @import("azito");

/// Reads the table `people` in `path`, and writes each name and age to `out`, one row per line.
fn printPeople(gpa: std.mem.Allocator, io: std.Io, path: []const u8, out: *std.Io.Writer) !void {
    // The caller supplies the clock and the random numbers. Reading does not use them.
    var clock: azito.ManualClock = .{};
    var prng: std.Random.DefaultPrng = .init(0);
    const files: azito.OsStorage = .init(gpa, io, .cwd(), path, clock.clock(), prng.random());
    const file = try files.openReadOnly();
    defer file.close();

    const db: *azito.Database = try .open(gpa, file, .{});
    defer db.close();

    // Names are not case-sensitive. A missing table gives `error.NoSuchTable`.
    const people = try db.table("People");
    var cursor = try people.cursor();
    defer cursor.deinit();

    var found = try cursor.first();
    while (found) : (found = try cursor.next()) {
        // The values are in the column order of `SELECT *`, and stay valid until the cursor moves.
        const row = try cursor.readRow();
        const name = try row[0].text.toUtf8(gpa);
        defer gpa.free(name);
        try out.print("{d}: {s}, ", .{ cursor.rowid().?, name });
        switch (row[1]) {
            .integer => |age| try out.print("{d}\n", .{age}),
            else => try out.writeAll("unknown\n"),
        }
    }
}

test "example: print every row of a table" {
    const gpa = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try printPeople(gpa, std.testing.io, "test/fixtures/reserved-0.db", &out.writer);
    try std.testing.expectEqualStrings(
        \\1: bob, 30
        \\2: Alice, unknown
        \\3: carol, 25
        \\4: BOB, unknown
        \\
    , out.written());
}

test "example: ask for rows with a SELECT statement" {
    const gpa = std.testing.allocator;
    var clock: azito.ManualClock = .{};
    var prng: std.Random.DefaultPrng = .init(0);
    const files: azito.OsStorage = .init(gpa, std.testing.io, .cwd(), "test/fixtures/reserved-0.db", clock.clock(), prng.random());
    const file = try files.openReadOnly();
    defer file.close();
    const db: *azito.Database = try .open(gpa, file, .{});
    defer db.close();

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var rows = try db.query("SELECT upper(name), age + 1 FROM people WHERE age > 18");
    defer rows.deinit();
    // The values stay valid until the next call of `next`. Text is always UTF-8 here.
    while (try rows.next()) |row| try out.writer.print("{s}: {d}\n", .{ row[0].text.bytes, row[1].integer });
    try std.testing.expectEqualStrings("BOB: 31\nCAROL: 26\n", out.written());
}

test "example: run a SELECT statement many times with other values" {
    const gpa = std.testing.allocator;
    var clock: azito.ManualClock = .{};
    var prng: std.Random.DefaultPrng = .init(0);
    const files: azito.OsStorage = .init(gpa, std.testing.io, .cwd(), "test/fixtures/reserved-0.db", clock.clock(), prng.random());
    const file = try files.openReadOnly();
    defer file.close();
    const db: *azito.Database = try .open(gpa, file, .{});
    defer db.close();

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const statement = try db.prepare("SELECT name FROM people WHERE age >= :age AND name <> ?2");
    defer statement.deinit();
    // A value is copied, and stays until another one is set.
    try statement.bind(2, .{ .text = .{ .bytes = "nobody" } });
    for ([_]i64{ 20, 30, 40 }) |age| {
        try statement.bindName(":age", .{ .integer = age });
        try out.writer.print("{d}:", .{age});
        var rows = try statement.query();
        // The statement can take new values and run again only after this.
        defer rows.deinit();
        while (try rows.next()) |row| try out.writer.print(" {s}", .{row[0].text.bytes});
        try out.writer.writeAll("\n");
    }
    try std.testing.expectEqualStrings("20: bob carol\n30: bob\n40:\n", out.written());
}

test "example: list the tables of a database" {
    const gpa = std.testing.allocator;
    var clock: azito.ManualClock = .{};
    var prng: std.Random.DefaultPrng = .init(0);
    const files: azito.OsStorage = .init(gpa, std.testing.io, .cwd(), "test/fixtures/reserved-0.db", clock.clock(), prng.random());
    const file = try files.openReadOnly();
    defer file.close();
    const db: *azito.Database = try .open(gpa, file, .{});
    defer db.close();

    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(gpa);
    for (try db.entries()) |entry| {
        if (entry.object == .table) try names.append(gpa, entry.name);
    }
    try std.testing.expectEqualDeep(&[_][]const u8{ "values", "people", "empty" }, names.items);
}
