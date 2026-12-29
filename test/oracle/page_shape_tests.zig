//! Tests of the page shapes that `data_gen.zig` makes. They look at the finished files with `dbstat` and pragmas.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;
const data_gen = @import("data_gen.zig");
const dump = @import("dump.zig");
const fake_sqlite3 = @import("fake.zig");
const oracle = @import("sqlite3.zig");
const Shape = data_gen.Shape;
const Shapes = data_gen.Shapes;
const Workspace = @import("workspace.zig").Workspace;

/// The fixed seeds run from 0 up to this number. They cover every page size, text encoding, auto_vacuum setting and reserve.
const seed_count = 50;

/// A seed whose settings make every shape.
const every_shape_seed = 10;

test "page shapes: the fixed seeds make every shape" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            _ = try checkFixedSeeds(space, sqlite3);
        }
    }.run);
}

test "page shapes: the fixed seeds make every shape when sqlite3 reserves 12 bytes by default" {
    try oracle.forEach(struct {
        fn run(space: Workspace, real: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const reserving = try fake_sqlite3.createReserving12(arena_state.allocator(), space, real);
            try testing.expectEqual(12, try checkFixedSeeds(space, reserving));
        }
    }.run);
}

/// Checks for each fixed seed that every shape it should make is there. Returns how many bytes are reserved in the files of the seeds that do not set the reserve.
fn checkFixedSeeds(space: Workspace, sqlite3: oracle.Sqlite3) !u8 {
    var seen: Shapes = .empty;
    var default_reserve: ?u8 = null;
    for (0..seed_count) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var log: Io.Writer.Allocating = .init(arena);
        errdefer std.debug.print("{s}", .{log.written()});

        const made = try data_gen.create(arena, space, sqlite3, seed, &log.writer);
        const found = try findShapes(arena, space, sqlite3, made.database, &log.writer);
        seen.setUnion(found.shapes);
        if (made.script.config.reserve == null) {
            if (default_reserve) |reserve| try testing.expectEqual(reserve, found.reserve);
            default_reserve = found.reserve;
        }
        var wanted: Shapes = .empty;
        for (std.enums.values(Shape)) |shape| {
            if (shape.fits(made.script.config)) wanted.insert(shape);
        }
        try expectShapes(wanted, found.shapes, &log.writer);
    }
    try testing.expect(seen.eql(.full));
    return default_reserve.?;
}

test "page shapes: stopping one shape fails only its own check" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            for (std.enums.values(Shape)) |stopped| {
                errdefer std.debug.print("stopped {t}\n", .{stopped});
                var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                var log: Io.Writer.Allocating = .init(arena);
                errdefer std.debug.print("{s}", .{log.written()});

                var shapes: Shapes = .full;
                shapes.remove(stopped);
                const made = try data_gen.createShapes(arena, space, sqlite3, every_shape_seed, shapes, &log.writer);
                const found = try findShapes(arena, space, sqlite3, made.database, &log.writer);
                try testing.expectEqualStrings("", log.written());
                try testing.expectError(error.ShapeMissing, expectShapes(.full, found.shapes, &log.writer));
                try testing.expectEqualStrings(try std.fmt.allocPrint(arena, "missing shape: {t}\n", .{stopped}), log.written());
                try space.dir.deleteFile(space.io, made.database);
            }
        }
    }.run);
}

/// Checks that every shape in `wanted` is there. Writes the names of the missing ones to `log`.
fn expectShapes(wanted: Shapes, found: Shapes, log: *Io.Writer) !void {
    var missing = wanted.differenceWith(found).iterator();
    var failed = false;
    while (missing.next()) |shape| {
        try log.print("missing shape: {t}\n", .{shape});
        failed = true;
    }
    if (failed) return error.ShapeMissing;
}

/// What `dbstat` tells about one tree.
const TreeStat = struct {
    depth: usize = 0,
    /// The longest chain of overflow pages.
    longest_chain: u32 = 0,
    overflow_pages: u32 = 0,
    leaves: u32 = 0,
    leaf_cells: u32 = 0,
    /// The total length of the payloads on the leaf pages.
    leaf_payload: u32 = 0,
    /// The largest payload, including the part that overflows.
    max_payload: u32 = 0,
    /// Some leaf has free space between its cells, left by deleted rows.
    has_freeblock: bool = false,
};

/// Collects the shapes that are in the finished file.
fn findShapes(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, database: []const u8, log: *Io.Writer) !struct { shapes: Shapes, reserve: u8 } {
    var buffer: [100]u8 = undefined;
    const header = try space.dir.readFile(space.io, database, &buffer);
    try testing.expectEqual(buffer.len, header.len);
    const reserve = buffer[20];

    const pragmas = try dump.query(arena, space, sqlite3, database, "PRAGMA page_size; PRAGMA freelist_count;", log);
    var numbers = std.mem.tokenizeScalar(u8, pragmas, '\n');
    const usable = try std.fmt.parseInt(u32, numbers.next().?, 10) - reserve;
    const free_pages = try std.fmt.parseInt(u32, numbers.next().?, 10);

    // The 2 bytes at offset 1 of a page are the position of the first freeblock, or 0 if there is none. Page 1 has them elsewhere, but it belongs to sqlite_schema, which is not used here.
    const rows = try dump.query(arena, space, sqlite3, database,
        \\SELECT name, path, pagetype, ncell, payload, mx_payload,
        \\ (SELECT hex(substr(data, 2, 2)) FROM sqlite_dbpage WHERE pgno = pageno) FROM dbstat;
    , log);
    var trees: std.StringHashMapUnmanaged(TreeStat) = .empty;
    var lines = std.mem.tokenizeScalar(u8, rows, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, '|');
        const entry = try trees.getOrPutValue(arena, fields.first(), .{});
        const tree = entry.value_ptr;
        const path = fields.next().?;
        const page_type = fields.next().?;
        const cells = try std.fmt.parseInt(u32, fields.next().?, 10);
        const payload = try std.fmt.parseInt(u32, fields.next().?, 10);
        const max_payload = try std.fmt.parseInt(u32, fields.next().?, 10);
        const freeblock = fields.next().?;

        // The path of an overflow page ends with its position in the chain, counted from 0 in hexadecimal, as in `/000/01a+000002`.
        if (std.mem.eql(u8, page_type, "overflow")) {
            const plus = std.mem.findScalarLast(u8, path, '+') orelse return error.UnexpectedPath;
            const position = try std.fmt.parseInt(u32, path[plus + 1 ..], 16);
            tree.longest_chain = @max(tree.longest_chain, position + 1);
            tree.overflow_pages += 1;
            continue;
        }
        // The root is `/`, and a child of it is `/000/`.
        tree.depth = @max(tree.depth, std.mem.countScalar(u8, path, '/'));
        tree.max_payload = @max(tree.max_payload, max_payload);
        if (!std.mem.eql(u8, page_type, "leaf")) continue;
        tree.leaves += 1;
        tree.leaf_cells += cells;
        tree.leaf_payload += payload;
        if (!std.mem.eql(u8, freeblock, "0000")) tree.has_freeblock = true;
    }

    var found: Shapes = .empty;
    for (std.enums.values(Shape)) |shape| {
        const tree = trees.get(shape.treeName()) orelse TreeStat{};
        const has_shape = if (shape.edge()) |edge| hasEdge(edge, usable, tree) else switch (shape) {
            .deep_table, .deep_index => tree.depth >= 3,
            .overflow_chain => tree.longest_chain >= 3,
            .deleted_rows => tree.has_freeblock,
            // If there are more free pages than one trunk page and the U/4-2 pages it can list, there are at least two trunk pages.
            .split_freelist => free_pages > 1 + (usable / 4 - 2),
            else => unreachable, // The edge shapes were handled above.
        };
        if (has_shape) found.insert(shape);
    }
    return .{ .shapes = found, .reserve = reserve };
}

/// Whether the tree has a single entry of exactly the edge size, split between the leaf and the overflow pages as the format says.
fn hasEdge(edge: data_gen.Edge, usable: u32, tree: TreeStat) bool {
    const payload = edge.payload(usable);
    const local = data_gen.localSize(edge.tree, usable, payload);
    const overflow_pages = std.math.divCeil(u32, payload - local, usable - 4) catch unreachable;
    return tree.leaves == 1 and tree.leaf_cells == 1 and tree.max_payload == payload and
        tree.leaf_payload == local and tree.overflow_pages == overflow_pages;
}

test "page shapes: edges follow the file format" {
    // The page size is 512 and nothing is reserved. M is 39.
    const Case = struct { shape: Shape, payload: u32, local: u32 };
    for ([_]Case{
        .{ .shape = .table_max_below, .payload = 476, .local = 476 },
        .{ .shape = .table_max_equal, .payload = 477, .local = 477 },
        .{ .shape = .table_max_above, .payload = 478, .local = 39 },
        .{ .shape = .table_spill_below, .payload = 984, .local = 476 },
        .{ .shape = .table_spill_equal, .payload = 985, .local = 477 },
        .{ .shape = .table_spill_above, .payload = 986, .local = 39 },
        .{ .shape = .index_max_below, .payload = 101, .local = 101 },
        .{ .shape = .index_max_equal, .payload = 102, .local = 102 },
        .{ .shape = .index_max_above, .payload = 103, .local = 39 },
        .{ .shape = .index_spill_below, .payload = 609, .local = 101 },
        .{ .shape = .index_spill_equal, .payload = 610, .local = 102 },
        .{ .shape = .index_spill_above, .payload = 611, .local = 39 },
    }) |case| {
        const edge = case.shape.edge().?;
        try testing.expectEqual(case.payload, edge.payload(512));
        try testing.expectEqual(case.local, data_gen.localSize(edge.tree, 512, case.payload));
    }
}
