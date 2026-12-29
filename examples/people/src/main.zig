//! Prints every row of the table `people` in a SQLite file.

const std = @import("std");
const azito = @import("azito");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) {
        std.debug.print("usage: people <file>\n", .{});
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

    const people = try db.table("people");
    var cursor = try people.cursor();
    defer cursor.deinit();

    var found = try cursor.first();
    while (found) : (found = try cursor.next()) {
        const row = try cursor.readRow();
        try printPerson(gpa, out, row);
    }
    try out.flush();
}

/// `row` has one value per column. The values are valid until the cursor moves.
fn printPerson(gpa: std.mem.Allocator, out: *std.Io.Writer, row: []const azito.database.Value) !void {
    if (row.len < 2) return error.TooFewColumns;
    // SQLite can store any type in any column, so check the type of each value.
    switch (row[0]) {
        .text => |text| {
            const name = try text.toUtf8(gpa);
            defer gpa.free(name);
            try out.writeAll(name);
        },
        else => try out.writeAll("(no name)"),
    }
    switch (row[1]) {
        .integer => |age| try out.print(" is {d}\n", .{age}),
        .null => try out.writeAll(" has no age\n"),
        else => try out.writeAll(" has an age that is not an integer\n"),
    }
}
