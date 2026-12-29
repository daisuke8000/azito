//! Tests `azito.check` on files made by the real sqlite3, and on the same files damaged in one place.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;
const azito = @import("azito");
const data_gen = @import("data_gen.zig");
const fixtures_tests = @import("fixtures_tests.zig");
const oracle = @import("sqlite3.zig");
const seeds = @import("seeds.zig");
const Problem = azito.check.Problem;
const Workspace = @import("workspace.zig").Workspace;

/// Checks `database`. Free the result with `space.gpa`.
fn checkDatabase(space: Workspace, database: []const u8) ![]const Problem {
    var clock: azito.ManualClock = .{};
    var prng: std.Random.DefaultPrng = .init(0);
    const files: azito.OsStorage = .init(space.gpa, space.io, space.dir, database, clock.clock(), prng.random());
    const file = try files.open();
    defer file.close();
    var report: azito.read_start.Report = .{};
    return azito.check.check(space.gpa, file, &report);
}

fn expectProblems(space: Workspace, database: []const u8, expected: []const Problem) !void {
    const problems = try checkDatabase(space, database);
    defer space.gpa.free(problems);
    try testing.expectEqualSlices(Problem, expected, problems);
}

test "check: the fixtures have no problems" {
    try oracle.forEach(struct {
        fn run(space: Workspace, _: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            for (try fixtures_tests.listFixtures(arena)) |fixture| {
                errdefer std.debug.print("{s}\n", .{fixture.name});
                try space.dir.writeFile(space.io, .{ .sub_path = "copy.db", .data = try fixture.read(arena, "db") });
                try expectProblems(space, "copy.db", &.{});
            }
        }
    }.run);
}

test "check: the databases of the fixed seeds have no problems" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            for (0..seeds.count) |seed| {
                errdefer std.debug.print("seed {d}\n", .{seed});
                var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                var log: Io.Writer.Allocating = .init(arena);
                errdefer std.debug.print("{s}", .{log.written()});
                const made = try data_gen.create(arena, space, sqlite3, seed, &log.writer);
                try expectProblems(space, made.database, &.{});
                try space.dir.deleteFile(space.io, made.database);
            }
        }
    }.run);
}

test "check: roots written on overflow pages of the schema are followed" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            // The name is stored twice, so the number of the root page is on the second or third overflow page.
            const name: [600]u8 = @splat('n');
            const sql = try std.fmt.allocPrint(arena,
                \\PRAGMA page_size = 512; PRAGMA auto_vacuum = 1;
                \\CREATE TABLE {s}(x); INSERT INTO {s} VALUES (zeroblob(5000));
                \\CREATE VIEW v AS SELECT 1;
            , .{ name, name });
            const result = try sqlite3.run(space, "long.db", &.{sql}, .{});
            defer result.deinit(space.gpa);
            try testing.expectEqualStrings("", result.stderr);
            try testing.expect(result.term.success());
            try expectProblems(space, "long.db", &.{});
        }
    }.run);
}

/// A copy of one fixture file in memory, used to find the places to damage.
const Image = struct {
    bytes: []u8,
    page_size: usize,
    usable: usize,

    fn init(bytes: []u8) Image {
        const page_size: usize = std.mem.readInt(u16, bytes[16..18], .big);
        return .{ .bytes = bytes, .page_size = page_size, .usable = page_size - bytes[20] };
    }

    fn page(self: Image, number: u32) []u8 {
        return self.bytes[(number - 1) * self.page_size ..][0..self.page_size];
    }

    fn at(self: Image, number: u32, offset: usize) *[4]u8 {
        return self.page(number)[offset..][0..4];
    }

    fn get(self: Image, number: u32, offset: usize) u32 {
        return std.mem.readInt(u32, self.at(number, offset), .big);
    }

    fn set(self: Image, number: u32, offset: usize, value: u32) void {
        std.mem.writeInt(u32, self.at(number, offset), value, .big);
    }

    /// The start of the entry for page `number` in the pointer map.
    fn mapEntry(self: Image, number: u32) *[5]u8 {
        const per_map: u32 = @intCast(self.usable / 5);
        const map = (number - 2) / (per_map + 1) * (per_map + 1) + 2;
        return self.bytes[(map - 1) * self.page_size + (number - map - 1) * 5 ..][0..5];
    }
};

/// Offsets in the file header.
const page_count_offset = 28;
const first_trunk_offset = 32;
const free_count_offset = 36;

const Damage = enum {
    free_count,
    unused_page,
    page_used_twice,
    map_type,
    map_parent,
    page_count_too_large,
    page_count_too_small,

    /// Damages `image` in one place, and returns the problems that must be found.
    /// The fixture has a freelist and a pointer map.
    fn apply(self: Damage, arena: Allocator, image: Image) ![]const Problem {
        const count = image.get(1, page_count_offset);
        const trunk = image.get(1, first_trunk_offset);
        const leaves = image.get(trunk, 4);
        try testing.expect(leaves >= 2);
        const first_leaf = image.get(trunk, 8);
        const second_leaf = image.get(trunk, 12);
        // The last page is a tree page or an overflow page, so the pointer map has its parent.
        const last_parent = std.mem.readInt(u32, image.mapEntry(count)[1..5], .big);
        try testing.expect(last_parent != 0);
        switch (self) {
            .free_count => {
                image.set(1, free_count_offset, image.get(1, free_count_offset) + 1);
                return arena.dupe(Problem, &.{.{ .kind = .freelist_count, .page = 1 }});
            },
            .unused_page => {
                // Raise only the count in the header. The file already has one more page at the end.
                image.set(1, page_count_offset, count + 1);
                return arena.dupe(Problem, &.{.{ .kind = .unused, .page = count + 1 }});
            },
            .page_used_twice => {
                // Both pages are free, so they still agree with the pointer map.
                image.set(trunk, 8, second_leaf);
                const problems = try arena.dupe(Problem, &.{
                    .{ .kind = .used_twice, .page = second_leaf },
                    .{ .kind = .unused, .page = first_leaf },
                });
                if (first_leaf < second_leaf) std.mem.swap(Problem, &problems[0], &problems[1]);
                return problems;
            },
            .map_type => {
                image.mapEntry(second_leaf)[0] = 5;
                return arena.dupe(Problem, &.{.{ .kind = .pointer_map, .page = second_leaf }});
            },
            .map_parent => {
                std.mem.writeInt(u32, image.mapEntry(count)[1..5], last_parent + 1, .big);
                return arena.dupe(Problem, &.{.{ .kind = .pointer_map, .page = count }});
            },
            .page_count_too_large => {
                image.set(1, page_count_offset, count + 1);
                return arena.dupe(Problem, &.{.{ .kind = .page_count, .page = 1 }});
            },
            .page_count_too_small => {
                // A file may be larger than its header says, so the problem is the place that points to the last page.
                image.set(1, page_count_offset, count - 1);
                return arena.dupe(Problem, &.{.{ .kind = .bad_reference, .page = last_parent }});
            },
        }
    }
};

test "check: one broken place in a real file gives its own problems, and sqlite3 also finds it broken" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const fixture = for (try fixtures_tests.listFixtures(arena)) |fixture| {
                if (std.mem.eql(u8, fixture.name, "auto-vacuum-incremental")) break fixture;
            } else return error.FixtureMissing;
            const sound = try fixture.read(arena, "db");
            for (std.enums.values(Damage)) |damage| {
                errdefer std.debug.print("{t}\n", .{damage});
                const image: Image = .init(try arena.dupe(u8, sound));
                const expected = try damage.apply(arena, image);
                const tail = try arena.alloc(u8, if (damage == .unused_page) image.page_size else 0);
                @memset(tail, 0);
                try space.dir.writeFile(space.io, .{ .sub_path = "broken.db", .data = try std.mem.concat(arena, u8, &.{ image.bytes, tail }) });
                try expectProblems(space, "broken.db", expected);

                const result = try sqlite3.run(space, "broken.db", &.{"PRAGMA integrity_check;"}, .{});
                defer result.deinit(space.gpa);
                errdefer std.debug.print("sqlite3 says: {s}{s}\n", .{ result.stdout, result.stderr });
                try testing.expect(!std.mem.eql(u8, std.mem.trim(u8, result.stdout, "\r\n"), "ok"));
            }
        }
    }.run);
}

/// Places to damage inside a tree page or in the shape of a tree. For a file with 512-byte pages, no pointer map and no reserved bytes.
/// The check of sqlite3 does not look at the limit on fragmented free bytes, so only the tests in `src/check.zig` cover it.
const TreeDamage = enum {
    freeblock_range,
    block_overlap,
    fragment_count,
    freeblock_order,
    rowid_order,
    key_below_left_child,
    key_not_below_next_child,
    leaf_depth,
    overflow_length,

    /// The root of table `t`. It has at least three leaves, and the first leaf has at least two freeblocks.
    const table_root = 2;
    /// The root of table `o`, whose single row overflows.
    const overflow_root = 3;
    const header_len = 8;
    const interior_header_len = 12;

    /// Damages `image` in one place, and returns the problem that must be found. Only `leaf_depth` also uses the empty page at the end.
    /// The page it adds there is a problem of its own, which the test expects too.
    fn apply(self: TreeDamage, image: Image) !Problem {
        const root = try readTree(image, table_root);
        try testing.expectEqual(.table_interior, root.kind);
        try testing.expect(root.cell_count >= 2);
        const first_leaf = (try root.cell(0)).table_interior.left_child;
        const second_leaf = (try root.cell(1)).table_interior.left_child;
        const leaf = try readTree(image, first_leaf);
        const leaf_bytes = image.page(first_leaf);
        const root_bytes = image.page(table_root);
        const first_block = try leaf.freeblockAt(leaf.first_freeblock);
        try testing.expect(first_block.next_offset != 0);
        const first_key = try root.placedCell(0);
        // The 1-byte rowid that follows the page number of the left child.
        const key = &root_bytes[first_key.offset + 4];
        try testing.expect(first_key.len == 5 and key.* < 0x7f);
        switch (self) {
            .freeblock_range => {
                setU16(leaf_bytes, 1, leaf.content_offset - 1);
                return .{ .kind = .tree_page, .page = first_leaf };
            },
            .block_overlap => {
                // Right after the freeblock comes the cell of a row that was kept.
                setU16(leaf_bytes, first_block.block.offset + 2, first_block.block.len + 1);
                return .{ .kind = .block_overlap, .page = first_leaf };
            },
            .fragment_count => {
                leaf_bytes[7] += 1;
                return .{ .kind = .fragment_count, .page = first_leaf };
            },
            .freeblock_order => {
                setU16(leaf_bytes, first_block.next_offset, first_block.block.offset);
                return .{ .kind = .freeblock_order, .page = first_leaf };
            },
            .rowid_order => {
                std.mem.swap([2]u8, leaf_bytes[header_len..][0..2], leaf_bytes[header_len + 2 ..][0..2]);
                return .{ .kind = .rowid_order, .page = first_leaf };
            },
            .key_below_left_child => {
                key.* -= 1;
                return .{ .kind = .rowid_order, .page = first_leaf };
            },
            .key_not_below_next_child => {
                key.* += 1;
                return .{ .kind = .rowid_order, .page = second_leaf };
            },
            .leaf_depth => {
                // Puts an interior page that has only a right child between the root and its right child.
                const count = image.get(1, page_count_offset);
                const added = image.page(count + 1);
                added[0] = 5;
                setU16(added, 5, image.usable);
                image.set(count + 1, interior_header_len - 4, root.right_child.?);
                image.set(table_root, interior_header_len - 4, count + 1);
                image.set(1, page_count_offset, count + 1);
                return .{ .kind = .leaf_depth, .page = table_root };
            },
            .overflow_length => {
                // A length that needs one more overflow page but keeps the same number of bytes on the page.
                const tree = try readTree(image, overflow_root);
                const placed = try tree.placedCell(0);
                const payload = placed.cell.table_leaf.payload;
                const len: u16 = @intCast(payload.len + image.usable - 4);
                try testing.expect(payload.len >= 0x80 and len < 0x4000);
                const bytes = image.page(overflow_root)[placed.offset..][0..2];
                bytes.* = .{ @intCast(len >> 7 | 0x80), @intCast(len & 0x7f) };
                var last = payload.overflow_page.?;
                while (image.get(last, 0) != 0) last = image.get(last, 0);
                return .{ .kind = .overflow_length, .page = last };
            },
        }
    }

    fn readTree(image: Image, number: u32) !azito.tree_page.TreePage {
        return .init(.{ .number = number, .bytes = image.page(number) }, @intCast(image.usable));
    }

    fn setU16(bytes: []u8, offset: usize, value: usize) void {
        std.mem.writeInt(u16, bytes[offset..][0..2], @intCast(value), .big);
    }
};

test "check: one broken place inside a tree of a real file gives its own problem, and sqlite3 also finds it broken" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const made = try sqlite3.run(space, "sound.db", &.{
                \\PRAGMA page_size = 512; PRAGMA auto_vacuum = 0;
                \\CREATE TABLE t(a INTEGER PRIMARY KEY, b); CREATE TABLE o(x);
                \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 60) INSERT INTO t SELECT i, zeroblob(40) FROM n;
                \\INSERT INTO o VALUES (zeroblob(2000));
                \\DELETE FROM t WHERE a IN (3, 5);
            }, .{});
            defer made.deinit(space.gpa);
            try testing.expectEqualStrings("", made.stderr);
            try testing.expect(made.term.success());
            try expectProblems(space, "sound.db", &.{});
            const sound = try space.dir.readFileAlloc(space.io, "sound.db", arena, .unlimited);
            for (std.enums.values(TreeDamage)) |damage| {
                errdefer std.debug.print("{t}\n", .{damage});
                // Except for `leaf_depth`, the page count in the header does not include the added page.
                const bytes = try arena.alloc(u8, sound.len + 512);
                @memcpy(bytes[0..sound.len], sound);
                @memset(bytes[sound.len..], 0);
                const image: Image = .init(bytes);
                const found = try damage.apply(image);
                // An interior page without cells must not be below the root. `leaf_depth` adds one as the last page.
                const added: Problem = .{ .kind = .tree_page, .page = image.get(1, page_count_offset) };
                const expected = [_]Problem{ found, added };
                try space.dir.writeFile(space.io, .{ .sub_path = "broken.db", .data = bytes });
                try expectProblems(space, "broken.db", expected[0..if (damage == .leaf_depth) 2 else 1]);

                const result = try sqlite3.run(space, "broken.db", &.{"PRAGMA integrity_check;"}, .{});
                defer result.deinit(space.gpa);
                errdefer std.debug.print("sqlite3 says: {s}{s}\n", .{ result.stdout, result.stderr });
                try testing.expect(!std.mem.eql(u8, std.mem.trim(u8, result.stdout, "\r\n"), "ok"));
            }
        }
    }.run);
}

test "check: randomly broken fixtures end with problems or an error" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var clock: azito.ManualClock = .{};
    var prng: std.Random.DefaultPrng = .init(0);
    const random = prng.random();
    var broken: usize = 0;
    for (try fixtures_tests.listFixtures(arena)) |fixture| {
        const sound = try fixture.read(arena, "db");
        for (0..200) |round| {
            errdefer std.debug.print("{s}, round {d}\n", .{ fixture.name, round });
            var mem: azito.MemStorage = .init(testing.allocator, clock.clock(), random);
            defer mem.deinit();
            const file = try mem.open();
            defer file.close();
            try file.writeAt(sound, 0);
            for (0..random.intRangeAtMost(usize, 1, 8)) |_| {
                // Aim half of them at the header and the first page, where `sqlite_schema` is.
                const limit = if (random.boolean()) @min(sound.len, 512) else sound.len;
                try file.writeAt(&.{random.int(u8)}, random.uintLessThan(usize, limit));
            }
            var report: azito.read_start.Report = .{};
            const problems = azito.check.check(testing.allocator, file, &report) catch |err| {
                try testing.expectEqual(error.Unsupported, err);
                continue;
            };
            defer testing.allocator.free(problems);
            if (problems.len > 0) broken += 1;
        }
    }
    try testing.expect(broken > 500);
}
