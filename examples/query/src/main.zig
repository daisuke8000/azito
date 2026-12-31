//! Runs `SELECT` statements on the table `people` of the sample database.

const std = @import("std");
const azito = @import("azito");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) {
        std.debug.print("usage: query <file>\n", .{});
        std.process.exit(2);
    }

    var buffer: [4096]u8 = undefined;
    var stdout: std.Io.File.Writer = .initStreaming(.stdout(), init.io, &buffer);
    const out = &stdout.interface;
    // If an error stops the program, still show the rows read before it.
    errdefer out.flush() catch {};

    // OsStorage takes a clock and a random source. Reading does not use them.
    var clock: azito.ManualClock = .{};
    var prng: std.Random.DefaultPrng = .init(0);
    const files: azito.OsStorage = .init(gpa, init.io, .cwd(), args[1], clock.clock(), prng.random());
    const file = try files.openReadOnly();
    defer file.close();

    const db: *azito.Database = try .open(gpa, file, .{});
    defer db.close();

    try printNextAges(db, out);
    try printOldestAges(db, out);
    try printByAge(db, out);
    try out.flush();
}

// SQLite can store any type in any column. In the sample database every name is text, so `.text` is safe below.
// The values of a row are valid until the next call of `next`.

fn printNextAges(db: *azito.Database, out: *std.Io.Writer) !void {
    var rows = try db.query("SELECT upper(name), age + 1 FROM people WHERE age > 18");
    defer rows.deinit();
    while (try rows.next()) |row| {
        try out.print("{s}: {d}\n", .{ row[0].text.bytes, row[1].integer });
    }
}

fn printOldestAges(db: *azito.Database, out: *std.Io.Writer) !void {
    var rows = try db.query("SELECT name, max(age) FROM people GROUP BY name");
    defer rows.deinit();
    while (try rows.next()) |row| switch (row[1]) {
        .integer => |age| try out.print("{s}: {d}\n", .{ row[0].text.bytes, age }),
        .null => try out.print("{s}: unknown\n", .{row[0].text.bytes}),
        else => return error.UnexpectedType,
    };
}

fn printByAge(db: *azito.Database, out: *std.Io.Writer) !void {
    const statement = try db.prepare("SELECT name FROM people WHERE age >= :age");
    defer statement.deinit();
    for ([_]i64{ 20, 30 }) |age| {
        try statement.bindName(":age", .{ .integer = age });
        var rows = try statement.query();
        defer rows.deinit();
        while (try rows.next()) |row| try out.print("{s}\n", .{row[0].text.bytes});
    }
}
