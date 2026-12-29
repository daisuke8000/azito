//! Tests that compare the order and the places of the pages that cursors read in a tree with `dbstat` in the real sqlite3.
//!
//! `path` in `dbstat` is the way from the root, written with cell numbers. The root is `/`, its second child is `/001/`, and the third
//! overflow page of the first entry on that child is `/001/000+000002`. The numbers are hexadecimal, and a right child has the cell count as its number.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;
const azito = @import("azito");
const data_gen = @import("data_gen.zig");
const dump = @import("dump.zig");
const Opened = @import("cursor_tests.zig").Opened;
const oracle = @import("sqlite3.zig");
const schema_tests = @import("schema_tests.zig");
const seeds = @import("seeds.zig");
const Level = @FieldType(azito.cursor.Cursor, "path").Level;
const Pager = azito.pager.Pager;
const Workspace = @import("workspace.zig").Workspace;

/// One row of `dbstat`.
const ExpectedPage = struct {
    tree: []const u8,
    path: []const u8,
    /// A line in the form that `Walker` writes.
    line: []const u8,

    /// In the order of tree names, and within a tree in the order in which a cursor reads forward.
    fn lessThan(_: void, a: ExpectedPage, b: ExpectedPage) bool {
        return switch (std.mem.order(u8, a.tree, b.tree)) {
            .lt => true,
            .gt => false,
            .eq => comparePaths(a.path, b.path) == .lt,
        };
    }
};

/// Tells which of two paths a cursor that reads forward reaches first. A parent comes before its children, and the overflow pages of an entry come after everything under its left child.
/// Numbers can have 4 digits, so compare them as numbers and not as text.
fn comparePaths(a: []const u8, b: []const u8) std.math.Order {
    var a_rest = a[1..];
    var b_rest = b[1..];
    while (a_rest.len > 0 and b_rest.len > 0) {
        const a_end = std.mem.findAny(u8, a_rest, "/+") orelse a_rest.len;
        const b_end = std.mem.findAny(u8, b_rest, "/+") orelse b_rest.len;
        const by_number = std.math.order(parseHex(a_rest[0..a_end]), parseHex(b_rest[0..b_end]));
        if (by_number != .eq) return by_number;
        const a_overflows = a_end < a_rest.len and a_rest[a_end] == '+';
        const b_overflows = b_end < b_rest.len and b_rest[b_end] == '+';
        if (a_overflows != b_overflows) return if (b_overflows) .lt else .gt;
        a_rest = a_rest[@min(a_end + 1, a_rest.len)..];
        b_rest = b_rest[@min(b_end + 1, b_rest.len)..];
    }
    return std.math.order(a_rest.len, b_rest.len);
}

fn parseHex(digits: []const u8) u32 {
    return std.fmt.parseInt(u32, digits, 16) catch unreachable; // `dbstat` always writes hexadecimal.
}

test "page walk: paths are in the order a cursor reaches the pages" {
    const ordered = [_][]const u8{
        "/",                   "/000/",           "/000/000/", "/000/000/002+000000", "/000/000/002+000001", "/000/000/002+00000a",
        "/000/000/00a+000000", "/000/000+000000", "/000/001/", "/001/",               "/fff/",               "/1000/",
    };
    for (ordered, 0..) |a, i| {
        for (ordered, 0..) |b, j| {
            errdefer std.debug.print("{s} and {s}\n", .{ a, b });
            try testing.expectEqual(std.math.order(i, j), comparePaths(a, b));
        }
    }
}

/// A line for every page in `dbstat`, in the order in which they should be read.
/// The number of unused bytes can depend on the version of sqlite3, so it is not compared here. `tree_page_tests.zig` corrects for that and compares it.
fn readExpected(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, database: []const u8, log: *Io.Writer) ![]const u8 {
    const rows = try dump.query(arena, space, sqlite3, database, "SELECT name, path, pageno, pagetype, ncell FROM dbstat;", log);
    var pages: std.ArrayList(ExpectedPage) = .empty;
    var lines = std.mem.tokenizeScalar(u8, rows, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, '|');
        const tree = fields.first();
        const path = fields.next() orelse return error.UnexpectedOutput;
        if (!std.mem.startsWith(u8, path, "/")) return error.UnexpectedOutput;
        try pages.append(arena, .{ .tree = tree, .path = path, .line = line });
    }
    std.mem.sort(ExpectedPage, pages.items, {}, ExpectedPage.lessThan);
    var out: Io.Writer.Allocating = .init(arena);
    for (pages.items) |page| try out.writer.print("{s}\n", .{page.line});
    return out.written();
}

/// One tree that has a root.
const Tree = struct {
    name: []const u8,
    root: u32,
    kind: enum { table, index },

    fn lessThan(_: void, a: Tree, b: Tree) bool {
        return std.mem.lessThan(u8, a.name, b.name);
    }
};

/// Returns `sqlite_schema` and every tree listed in it, in the order of their names.
fn listTrees(arena: Allocator, space: Workspace, database: []const u8) ![]const Tree {
    const schema = try schema_tests.readSchema(space, database);
    defer schema.deinit();
    var trees: std.ArrayList(Tree) = .empty;
    try trees.append(arena, .{ .name = "sqlite_schema", .root = 1, .kind = .table });
    for (schema.entries) |entry| {
        const is_table = switch (entry.object) {
            .index => false,
            .table => |table| switch (table) {
                .definition => |definition| !definition.without_rowid,
                .virtual, .unreadable => return error.Unsupported,
            },
            .view, .trigger => continue,
        };
        try trees.append(arena, .{ .name = try arena.dupe(u8, entry.name), .root = entry.root_page, .kind = if (is_table) .table else .index });
    }
    std.mem.sort(Tree, trees.items, {}, Tree.lessThan);
    return trees.items;
}

/// Writes the pages that a cursor reads to `out`, in the order they are read.
const Walker = struct {
    /// Its cache is large enough never to drop a page. The page numbers stay in `frames` in the order they were first read.
    pager: *Pager,
    /// How many of `frames` have been written.
    written: usize = 0,
    out: *Io.Writer,

    /// The pages read since the last call.
    fn takeNew(self: *Walker) []const u32 {
        const numbers = self.pager.frames.keys()[self.written..];
        self.written += numbers.len;
        return numbers;
    }

    /// Reads every entry of a tree forward, including the payload.
    fn walk(self: *Walker, gpa: Allocator, name: []const u8, cursor: anytype) !void {
        var found = try cursor.first();
        if (!found) {
            // In an empty tree, the cursor reads only the root and leaves no path.
            try testing.expectEqualSlices(u32, &.{cursor.path.root}, self.takeNew());
            return self.out.print("{s}|/|{d}|leaf|0\n", .{ name, cursor.path.root });
        }
        while (found) : (found = try cursor.next()) {
            const levels = cursor.path.levels[0..cursor.path.depth];
            const numbers = self.takeNew();
            // The tree pages that were just read should be the lower end of the path, from top to bottom. If the cursor read any other page, the numbers do not match.
            try testing.expect(numbers.len <= levels.len);
            const kept = levels.len - numbers.len;
            for (numbers, levels[kept..], kept..) |number, level, depth| {
                try testing.expectEqual(level.page.number, number);
                try self.out.print("{s}|", .{name});
                try self.writePath(levels[0..depth]);
                try self.out.print("|{d}|{s}|{d}\n", .{ number, if (level.tree.kind.isLeaf()) "leaf" else "internal", level.tree.cell_count });
            }

            const content = try cursor.readContent(gpa);
            content.deinit(gpa);
            for (self.takeNew(), 0..) |number, position| {
                try self.out.print("{s}|", .{name});
                try self.writePath(levels[0 .. levels.len - 1]);
                try self.out.print("{x:0>3}+{x:0>6}|{d}|overflow|0\n", .{ levels[levels.len - 1].index, position, number });
            }
        }
        // Moving past the end reads no other page.
        try testing.expectEqual(0, self.takeNew().len);
    }

    /// The path of the page below `parents`.
    fn writePath(self: *Walker, parents: []const Level) !void {
        try self.out.writeByte('/');
        for (parents) |level| try self.out.print("{x:0>3}/", .{level.index});
    }
};

/// Reads every tree of `database`, and compares the order and the places of the pages with `dbstat`.
fn expectSameWalk(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, database: []const u8, log: *Io.Writer) !void {
    const expected = try readExpected(arena, space, sqlite3, database, log);
    const trees = try listTrees(arena, space, database);

    var opened: Opened = undefined;
    try opened.open(space, database);
    defer opened.deinit();
    const usable_size = opened.header.usableSize();
    var pager: Pager = .init(space.gpa, opened.file, opened.header, opened.header.page_count);
    defer pager.deinit();
    var actual: Io.Writer.Allocating = .init(arena);
    var walker: Walker = .{ .pager = &pager, .out = &actual.writer };
    for (trees) |tree| {
        errdefer log.print("tree: {s}\n", .{tree.name}) catch {}; // Do not hide the original error.
        switch (tree.kind) {
            inline else => |kind| {
                const Cursor = switch (kind) {
                    .table => azito.cursor.Cursor,
                    .index => azito.index_cursor.IndexCursor,
                };
                var cursor: Cursor = .init(&pager, usable_size, tree.root);
                defer cursor.deinit();
                try walker.walk(space.gpa, tree.name, &cursor);
            },
        }
    }
    try dump.compare(expected, actual.written(), log);
}

test "page walk: the cursors read the pages of every tree of the seeds in the places dbstat gives" {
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
                try expectSameWalk(arena, space, sqlite3, made.database, &log.writer);
                try space.dir.deleteFile(space.io, made.database);
            }
        }
    }.run);
}
