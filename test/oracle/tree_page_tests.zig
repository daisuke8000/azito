//! Tests that compare the tree pages that `azito.tree_page` reads with `dbstat` in the real sqlite3.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;
const azito = @import("azito");
const data_gen = @import("data_gen.zig");
const dump = @import("dump.zig");
const fixtures_tests = @import("fixtures_tests.zig");
const oracle = @import("sqlite3.zig");
const seeds = @import("seeds.zig");
const Kind = azito.tree_page.Kind;
const TreePage = azito.tree_page.TreePage;
const Workspace = @import("workspace.zig").Workspace;

/// The values to compare. Each one is a column of `dbstat` or follows from one.
const Stat = struct {
    kind: Kind,
    cells: u32,
    /// The total length of the payloads that stay on the page.
    payload: u32,
    unused: i64,
};

const ExpectedPage = struct { number: u32, stat: Stat };

/// Every page of tables and indexes in `dbstat`, except overflow pages.
fn readExpected(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, database: []const u8, log: *Io.Writer) ![]const ExpectedPage {
    // `dbstat` tells only whether a page is a leaf or internal, so use the schema to decide whether the tree is a table tree. A `WITHOUT ROWID` table is an index tree.
    const rows = try dump.query(arena, space, sqlite3, database,
        \\WITH tables AS MATERIALIZED (SELECT name FROM pragma_table_list WHERE schema = 'main' AND NOT wr)
        \\SELECT pageno, iif(name IN (SELECT name FROM tables), 'table', 'index') || '_' || pagetype,
        \\ ncell, payload, unused, pgsize FROM dbstat WHERE pagetype <> 'overflow' ORDER BY pageno;
    , log);
    const kinds: std.StaticStringMap(Kind) = .initComptime(.{
        .{ "table_leaf", .table_leaf },
        .{ "table_internal", .table_interior },
        .{ "index_leaf", .index_leaf },
        .{ "index_internal", .index_interior },
    });
    var pages: std.ArrayList(ExpectedPage) = .empty;
    var lines = std.mem.tokenizeAny(u8, rows, "\r\n");
    while (lines.next()) |line| {
        var fields: [6][]const u8 = undefined;
        var parts = std.mem.splitScalar(u8, line, '|');
        for (&fields) |*field| field.* = parts.next() orelse return error.UnexpectedOutput;
        if (parts.next() != null) return error.UnexpectedOutput;
        try pages.append(arena, .{ .number = try std.fmt.parseInt(u32, fields[0], 10), .stat = .{
            .kind = kinds.get(fields[1]) orelse return error.UnexpectedOutput,
            .cells = try std.fmt.parseInt(u32, fields[2], 10),
            .payload = try std.fmt.parseInt(u32, fields[3], 10),
            .unused = correctUnused(try std.fmt.parseInt(i64, fields[4], 10), try std.fmt.parseInt(u32, fields[5], 10)),
        } });
    }
    return pages.items;
}

/// In some versions, such as 3.54, `dbstat` does not read a content start of 0 as 65536, and gives a negative number for an empty page of 65536 bytes. This adds the difference.
fn correctUnused(unused: i64, page_size: u32) i64 {
    return if (page_size == 65536 and unused < 0) unused + 65536 else unused;
}

test "tree_page: only negative unused bytes of 65536-byte pages are corrected" {
    try testing.expectEqual(65528, correctUnused(-8, 65536));
    try testing.expectEqual(65528, correctUnused(65528, 65536));
    try testing.expectEqual(0, correctUnused(0, 65536));
    try testing.expectEqual(-8, correctUnused(-8, 32768));
}

fn readStat(page: TreePage) !Stat {
    var payload_len: usize = 0;
    for (0..page.cell_count) |i| {
        payload_len += switch (try page.cell(i)) {
            .table_interior => 0,
            inline else => |cell| cell.payload.local.len,
        };
    }
    return .{
        .kind = page.kind,
        .cells = page.cell_count,
        .payload = @intCast(payload_len),
        .unused = @intCast(try page.unusedLen()),
    };
}

/// Compares every tree page of `database` with `dbstat`, and adds the kinds it found to `seen`.
fn expectSameStats(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, database: []const u8, seen: *std.EnumSet(Kind), log: *Io.Writer) !void {
    const expected = try readExpected(arena, space, sqlite3, database, log);
    try testing.expect(expected.len > 0);

    var clock: azito.ManualClock = .{};
    var prng: std.Random.DefaultPrng = .init(0);
    const files: azito.OsStorage = .init(space.gpa, space.io, space.dir, database, clock.clock(), prng.random());
    const file = try files.open();
    defer file.close();
    const header = (try azito.header.read(file)).?;
    var pager: azito.pager.Pager = .init(space.gpa, file, header, 1);
    defer pager.deinit();
    for (expected) |entry| {
        errdefer std.debug.print("{s}, page {d}\n", .{ database, entry.number });
        const page = try pager.borrow(entry.number);
        defer pager.release(page);
        const actual = try readStat(try .init(page, header.usableSize()));
        try testing.expectEqual(entry.stat, actual);
        seen.insert(actual.kind);
    }
}

test "tree_page: every page of the fixed seeds is the same as in dbstat" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var seen: std.EnumSet(Kind) = .empty;
            for (0..seeds.count) |seed| {
                errdefer std.debug.print("seed {d}\n", .{seed});
                var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                var log: Io.Writer.Allocating = .init(arena);
                errdefer std.debug.print("{s}", .{log.written()});

                const made = try data_gen.create(arena, space, sqlite3, seed, &log.writer);
                try expectSameStats(arena, space, sqlite3, made.database, &seen, &log.writer);
                try space.dir.deleteFile(space.io, made.database);
            }
            try testing.expect(seen.eql(.full));
        }
    }.run);
}

test "tree_page: every page of the fixtures is the same as in dbstat" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var seen: std.EnumSet(Kind) = .empty;
            for (try fixtures_tests.listFixtures(arena)) |fixture| {
                var log: Io.Writer.Allocating = .init(arena);
                errdefer std.debug.print("{s}: {s}\n", .{ fixture.name, log.written() });
                try space.dir.writeFile(space.io, .{ .sub_path = "copy.db", .data = try fixture.read(arena, "db") });
                try expectSameStats(arena, space, sqlite3, "copy.db", &seen, &log.writer);
            }
            try testing.expect(seen.eql(.full));
        }
    }.run);
}
