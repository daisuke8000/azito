//! Tests that compare the payloads that `azito.overflow` joins with what the real sqlite3 returns.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;
const azito = @import("azito");
const data_gen = @import("data_gen.zig");
const dump = @import("dump.zig");
const oracle = @import("sqlite3.zig");
const Tree = data_gen.Tree;
const Workspace = @import("workspace.zig").Workspace;

/// How many bytes to reserve at the end of each page. null is the default of sqlite3.
const reserves = [_]?u8{ null, 32 };

/// The integer 1 is stored without any content, so start from 2 to make every rowid take 1 byte.
const first_rowid = 2;

test "overflow: rows around the X and K edges are the same as sqlite3 reads them" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            for ([_]u32{ 512, 4096, 65536 }) |page_size| {
                for (reserves) |reserve| {
                    for (std.enums.values(Tree)) |tree| {
                        errdefer std.debug.print("page size {d}, reserve {?d}, {t}\n", .{ page_size, reserve, tree });
                        try checkEdges(space, sqlite3, page_size, reserve, tree);
                    }
                }
            }
        }
    }.run);
}

fn checkEdges(space: Workspace, sqlite3: oracle.Sqlite3, page_size: u32, reserve: ?u8, tree: Tree) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var log: Io.Writer.Allocating = .init(arena);
    errdefer std.debug.print("{s}", .{log.written()});

    const database = try std.fmt.allocPrint(arena, "{d}-{?d}-{t}.db", .{ page_size, reserve, tree });
    var settings: std.ArrayList([]const u8) = .empty;
    if (reserve) |bytes| try settings.append(arena, try std.fmt.allocPrint(arena, ".filectrl reserve_bytes {d}", .{bytes}));
    try settings.append(arena, try std.fmt.allocPrint(arena, "PRAGMA page_size = {d}; CREATE TABLE t(a);", .{page_size}));
    if (tree == .index) try settings.append(arena, "CREATE INDEX i ON t(a);");
    const created = try sqlite3.run(space, database, settings.items, .{});
    defer created.deinit(space.gpa);
    if (!created.term.success() or created.stderr.len > 0) {
        try log.writer.print("cannot create {s}: {s}\n", .{ database, created.stderr });
        return error.CannotCreateDatabase;
    }

    var clock: azito.ManualClock = .{};
    var prng: std.Random.DefaultPrng = .init(0);
    const files: azito.OsStorage = .init(space.gpa, space.io, space.dir, database, clock.clock(), prng.random());
    // The default reserve depends on the version, so read the usable size from the file that was made.
    const usable = usable: {
        const file = try files.open();
        defer file.close();
        const header = (try azito.header.read(file)).?;
        try testing.expectEqual(page_size, header.page_size);
        if (reserve) |bytes| try testing.expectEqual(bytes, header.reserved);
        break :usable header.usableSize();
    };

    const lens = edgeLens(tree, usable);
    for (lens, first_rowid..) |len, rowid| {
        const insert = try std.fmt.allocPrint(arena, "INSERT INTO t(rowid, a) VALUES ({d}, randomblob({d}));", .{ rowid, try blobLen(tree, len) });
        _ = try dump.query(arena, space, sqlite3, database, insert, &log.writer);
    }
    const expected = try dump.query(arena, space, sqlite3, database, switch (tree) {
        .table => "SELECT rowid, hex(a) FROM t NOT INDEXED ORDER BY rowid;",
        .index => "SELECT rowid, hex(a) FROM t INDEXED BY i WHERE a > x'' ORDER BY rowid;",
    }, &log.writer);

    const file = try files.open();
    defer file.close();
    const header = (try azito.header.read(file)).?;
    // Room for only a tree page and one overflow page.
    var pager: azito.pager.Pager = .init(space.gpa, file, header, 2);
    defer pager.deinit();

    // Ask sqlite3 for the numbers of the tree pages, so that this does not depend on how azito walks a tree.
    const list_pages = try std.fmt.allocPrint(
        arena,
        "SELECT pageno FROM dbstat WHERE name = '{s}' AND pagetype <> 'overflow' ORDER BY pageno;",
        .{if (tree == .table) "t" else "i"},
    );
    var rows: [lens.len]?[]const u8 = @splat(null);
    var numbers = std.mem.tokenizeAny(u8, try dump.query(arena, space, sqlite3, database, list_pages, &log.writer), "\r\n");
    while (numbers.next()) |number| {
        const page = try pager.borrow(try std.fmt.parseInt(u32, number, 10));
        defer pager.release(page);
        const tree_page: azito.tree_page.TreePage = try .init(page, usable);
        for (0..tree_page.cell_count) |i| {
            const payload = switch (try tree_page.cell(i)) {
                .table_interior => continue,
                inline else => |cell| cell.payload,
            };
            const reader: azito.overflow.PayloadReader = try .init(&pager, usable, payload);
            const content = try reader.readAll(space.gpa);
            defer content.deinit(space.gpa);
            try testing.expectEqual(payload.overflow_page == null, content.allocated == null);
            try checkRanges(arena, reader, content.bytes, usable);

            var record: azito.record.Reader = try .init(content.bytes);
            const blob = (try record.next()).?.blob;
            const rowid = switch (try tree_page.cell(i)) {
                .table_leaf => |cell| cell.rowid,
                else => (try record.next()).?.integer,
            };
            const row = &rows[@intCast(rowid - first_rowid)];
            try testing.expectEqual(null, row.*);
            // Check that it was written with the length of the intended edge.
            try testing.expectEqual(lens[@intCast(rowid - first_rowid)], payload.len);
            row.* = try std.fmt.allocPrint(arena, "{d}|{X}\n", .{ rowid, blob });
        }
    }
    var actual: Io.Writer.Allocating = .init(arena);
    for (rows) |row| try actual.writer.writeAll(row orelse return error.RowMissing);
    try dump.compare(expected, actual.written(), &log.writer);
}

/// One below, at and one above the edges X and K, and the lengths that need 3 and 4 overflow pages.
fn edgeLens(tree: Tree, usable: u32) [8]u32 {
    var lens: [8]u32 = undefined;
    for ([_]i2{ -1, 0, 1 }, 0..) |offset, i| {
        lens[i] = (data_gen.Edge{ .tree = tree, .kind = .max, .offset = offset }).payload(usable);
        lens[3 + i] = (data_gen.Edge{ .tree = tree, .kind = .spill, .offset = offset }).payload(usable);
    }
    lens[6] = data_gen.maxLocal(tree, usable) + 3 * (usable - 4);
    lens[7] = lens[6] + 1;
    return lens;
}

/// The length of the blob in column `a` that makes the payload exactly `payload_len` bytes.
fn blobLen(tree: Tree, payload_len: u32) !u32 {
    // An index payload also has 1 byte each for the type and the value of the rowid.
    const rowid_len: u32 = if (tree == .index) 2 else 0;
    for (1..10) |type_len| {
        const len = payload_len - 1 - rowid_len - @as(u32, @intCast(type_len));
        if (azito.number.varintLen(@as(u64, len) * 2 + 12) == type_len) return len;
    }
    return error.UnreachableLength;
}

/// Checks that ranges across the joins, and at the start and the end, are the same as those parts of the whole.
fn checkRanges(arena: Allocator, reader: azito.overflow.PayloadReader, whole: []const u8, usable: u32) !void {
    const local_len = reader.payload.local.len;
    var seams: std.ArrayList(usize) = .empty;
    try seams.append(arena, 0);
    var seam = local_len;
    while (seam < whole.len) : (seam += usable - 4) try seams.append(arena, seam);
    try seams.append(arena, whole.len);
    for (seams.items) |at| {
        const start = at -| 3;
        const end = @min(at + 3, whole.len);
        var buffer: [6]u8 = undefined;
        try reader.readRange(buffer[0 .. end - start], @intCast(start));
        try testing.expectEqualSlices(u8, whole[start..end], buffer[0 .. end - start]);
    }
}
