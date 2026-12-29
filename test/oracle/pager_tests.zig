//! Tests that compare the pages that `azito.pager` reads with `sqlite_dbpage` in the real sqlite3.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;
const azito = @import("azito");
const dump = @import("dump.zig");
const fixtures_tests = @import("fixtures_tests.zig");
const oracle = @import("sqlite3.zig");
const Workspace = @import("workspace.zig").Workspace;

/// Returns every page of `sqlite_dbpage`, in the order of their numbers.
fn readExpected(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, database: []const u8, log: *Io.Writer) ![]const []const u8 {
    const output = try dump.query(arena, space, sqlite3, database, "SELECT pgno, hex(data) FROM sqlite_dbpage ORDER BY pgno;", log);
    var pages: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.tokenizeAny(u8, output, "\r\n");
    while (lines.next()) |line| {
        const number, const hex = std.mem.cutScalar(u8, line, '|') orelse return error.UnexpectedOutput;
        try testing.expectEqual(pages.items.len + 1, try std.fmt.parseInt(u32, number, 10));
        const bytes = try arena.alloc(u8, hex.len / 2);
        try pages.append(arena, try std.fmt.hexToBytes(bytes, hex));
    }
    return pages.items;
}

fn expectSamePages(space: Workspace, database: []const u8, capacity: usize, expected: []const []const u8) !void {
    var clock: azito.ManualClock = .{};
    var prng: std.Random.DefaultPrng = .init(0);
    const files: azito.OsStorage = .init(space.gpa, space.io, space.dir, database, clock.clock(), prng.random());
    const file = try files.open();
    defer file.close();
    const header = (try azito.header.read(file)).?;
    try testing.expectEqual(expected.len, header.page_count);
    var pager: azito.pager.Pager = .init(space.gpa, file, header, capacity);
    defer pager.deinit();
    // The second round also reads pages that are still in the cache.
    for (0..2) |_| {
        for (expected, 1..) |bytes, number| {
            errdefer std.debug.print("page {d}, capacity {d}\n", .{ number, capacity });
            const page = try pager.borrow(@intCast(number));
            defer pager.release(page);
            try testing.expectEqualSlices(u8, bytes, page.bytes);
        }
    }
    try testing.expectError(error.Corrupt, pager.borrow(header.page_count + 1));
}

test "pager: every page of the fixtures is the same as in sqlite_dbpage" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            for (try fixtures_tests.listFixtures(arena)) |fixture| {
                var log: Io.Writer.Allocating = .init(arena);
                errdefer std.debug.print("{s}: {s}\n", .{ fixture.name, log.written() });
                try space.dir.writeFile(space.io, .{ .sub_path = "copy.db", .data = try fixture.read(arena, "db") });
                const expected = try readExpected(arena, space, sqlite3, "copy.db", &log.writer);
                // Room for one page, for too few, and for all of them.
                for ([_]usize{ 1, 3, expected.len }) |capacity| {
                    try expectSamePages(space, "copy.db", capacity, expected);
                }
            }
        }
    }.run);
}
