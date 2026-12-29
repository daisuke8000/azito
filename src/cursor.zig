//! Walks the tree of a table and reads its rows in rowid order.
//!
//! Index trees are read by `index_cursor.zig`. Changes made to the file by other connections during
//! the read are not considered.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Cell = @import("tree_page.zig").Cell;
const overflow = @import("overflow.zig");
const Pager = @import("pager.zig").Pager;
const Path = @import("tree_path.zig").Path;
const tree_fixture = @import("tree_fixture.zig");
const tree_path = @import("tree_path.zig");
const TreePage = @import("tree_page.zig").TreePage;
const testing = std.testing;

/// The maximum number of pages from the root to a leaf.
pub const max_depth = tree_path.max_depth;

/// A broken tree gives `error.Corrupt`.
pub const Error = tree_path.Error;

/// The result of a search.
pub const Found = enum {
    /// Stopped at the row with exactly that rowid.
    exact,
    /// There is no row with that rowid. Stopped at the first row with a larger one.
    greater,
    /// There is no row with that rowid or a larger one.
    none,
};

/// Points to one row of a table. A new cursor points to no row.
///
/// Only the leaf of the current row and the pages from the root to it are kept borrowed. Nothing is
/// borrowed while the cursor points to no row. To move, the cache of the `Pager` needs room for as
/// many pages as the tree is deep, and to read overflowing content, one more page. Call `deinit`
/// when done.
pub const Cursor = struct {
    path: Path,
    direction: Direction = .forward,

    const Direction = enum { forward, backward };

    /// Where to head for when following children.
    const Target = union(enum) { first, last, rowid: i64 };

    /// `usable_size` is the value of `Header.usableSize`. `root` is the number of the table's root
    /// page.
    pub fn init(pager: *Pager, usable_size: u32, root: u32) Cursor {
        return .{ .path = .{ .pager = pager, .usable_size = usable_size, .root = root, .kind = .table } };
    }

    /// Returns the borrowed pages. Call it before the `Pager` is freed.
    pub fn deinit(self: *Cursor) void {
        self.path.reset(.none);
        self.* = undefined;
    }

    /// Moves to the first row. Returns false if there are no rows.
    pub fn first(self: *Cursor) Error!bool {
        return self.path.settle(self.start(.first, .forward));
    }

    /// Moves to the last row. Returns false if there are no rows.
    pub fn last(self: *Cursor) Error!bool {
        return self.path.settle(self.start(.last, .backward));
    }

    /// Moves to the first row whose rowid is `rowid` or larger.
    pub fn seek(self: *Cursor, rowid: i64) Error!Found {
        if (!try self.path.settle(self.seekRow(rowid))) return .none;
        return if (self.currentRowid() == rowid) .exact else .greater;
    }

    /// Moves to the next row. Past the end, returns false and the cursor points to no row. If it
    /// already points to no row, returns false without moving.
    pub fn next(self: *Cursor) Error!bool {
        return self.step(.forward);
    }

    /// Moves to the previous row. Otherwise the same as `next`.
    pub fn previous(self: *Cursor) Error!bool {
        return self.step(.backward);
    }

    /// The rowid of the current row. Can be called only while the cursor points to a row.
    pub fn currentRowid(self: *const Cursor) i64 {
        return self.path.state.item.table_leaf.rowid;
    }

    /// The whole content of the current row. Can be called only while the cursor points to a row.
    /// Call `Content.deinit` when done with it. Content that fits in one page is not copied but
    /// points into the leaf, so it is valid only until the cursor moves.
    pub fn readContent(self: *const Cursor, gpa: Allocator) Error!overflow.Content {
        return self.path.readContent(gpa);
    }

    fn step(self: *Cursor, direction: Direction) Error!bool {
        if (!try self.path.isPlaced()) return false;
        if (self.direction != direction) {
            self.direction = direction;
            self.path.turn();
        }
        return self.path.settle(self.advance());
    }

    fn start(self: *Cursor, target: Target, direction: Direction) Error!?Cell {
        self.path.restart();
        self.direction = direction;
        try self.descend(self.path.root, target);
        const leaf = self.path.top();
        // Only the root of a table without rows is an empty leaf.
        if (leaf.tree.cell_count == 0) return null;
        if (leaf.index == leaf.tree.cell_count) return self.advance();
        return try self.path.readCell();
    }

    fn seekRow(self: *Cursor, rowid: i64) Error!?Cell {
        const row = try self.start(.{ .rowid = rowid }, .forward) orelse return null;
        // When the search moved on to the next leaf, a tree with broken order must not make it stop
        // at a row smaller than the one searched for.
        if (row.table_leaf.rowid < rowid) return error.Corrupt;
        return row;
    }

    /// Moves to the neighboring cell in the current leaf, or to the nearest cell of the neighboring
    /// leaf in `direction`.
    fn advance(self: *Cursor) Error!?Cell {
        if (self.stepIndex()) return try self.path.readCell();
        self.path.pop();
        while (self.path.depth > 0) : (self.path.pop()) {
            if (!self.stepIndex()) continue;
            try self.descend(try self.path.top().child(), switch (self.direction) {
                .forward => .first,
                .backward => .last,
            });
            return try self.path.readCell();
        }
        return null;
    }

    /// Moves the `index` of the bottom level by one. At the edge, returns false without moving.
    fn stepIndex(self: *Cursor) bool {
        const level = self.path.top();
        switch (self.direction) {
            .forward => {
                const end: usize = level.tree.cell_count + @intFromBool(!level.tree.kind.isLeaf());
                if (level.index + 1 >= end) return false;
                level.index += 1;
            },
            .backward => {
                if (level.index == 0) return false;
                level.index -= 1;
            },
        }
        return true;
    }

    /// Goes down from `page_number` to a leaf. The `index` in the leaf becomes `cell_count` if the
    /// leaf has no row at or after `target`.
    fn descend(self: *Cursor, page_number: u32, target: Target) Error!void {
        var child = page_number;
        while (true) {
            try self.path.push(child);
            const level = self.path.top();
            const cell_count = level.tree.cell_count;
            const is_leaf = level.tree.kind.isLeaf();
            level.index = switch (target) {
                .first => 0,
                .last => if (is_leaf) cell_count -| 1 else cell_count,
                .rowid => |rowid| try lowerBound(level.tree, rowid),
            };
            if (is_leaf) return;
            child = try level.child();
        }
    }

    /// The first cell whose rowid is `rowid` or larger, or `cell_count` if there is none.
    fn lowerBound(tree: TreePage, rowid: i64) Error!usize {
        var low: usize = 0;
        var high: usize = tree.cell_count;
        while (low < high) {
            const middle = low + (high - low) / 2;
            const found = switch (try tree.cell(middle)) {
                inline .table_interior, .table_leaf => |cell| cell.rowid,
                .index_interior, .index_leaf => unreachable, // Refused by `Path.push`.
            };
            if (found < rowid) low = middle + 1 else high = middle;
        }
        return low;
    }
};

const Fixture = tree_fixture.Fixture;
const Node = tree_fixture.Node;
const test_page_size = tree_fixture.test_page_size;
const test_usable_size = tree_fixture.test_usable_size;
const testContent = tree_fixture.testContent;

/// A tree of depth 3 with page 2 as its root. The leaves have no rows for 25 and 60, which appear
/// on interior pages.
const sound_nodes = [_]Node{
    .{ .interior = .{ .cells = &.{.{ 3, 60 }}, .right = 4 } },
    .{ .interior = .{ .cells = &.{ .{ 5, -10 }, .{ 6, 25 } }, .right = 7 } },
    .{ .interior = .{ .cells = &.{.{ 8, 80 }}, .right = 9 } },
    .{ .leaf = &.{ std.math.minInt(i64), -10 } },
    .{ .leaf = &.{ 0, 10, 20 } },
    .{ .leaf = &.{ 30, 50 } },
    .{ .leaf = &.{ 70, 80 } },
    .{ .leaf = &.{ 90, std.math.maxInt(i64) } },
};
const sound_rowids = [_]i64{ std.math.minInt(i64), -10, 0, 10, 20, 30, 50, 70, 80, 90, std.math.maxInt(i64) };

fn expectRow(cursor: *const Cursor, rowid: i64) !void {
    try testing.expectEqual(rowid, cursor.currentRowid());
    // Content that fits in one page is read without copying.
    const content = try cursor.readContent(testing.failing_allocator);
    defer content.deinit(testing.failing_allocator);
    try testing.expectEqualSlices(u8, &testContent(rowid), content.bytes);
}

/// Checks that reading forward and backward both give `rowids`.
fn expectRows(cursor: *Cursor, rowids: []const i64) !void {
    var found = try cursor.first();
    for (rowids) |rowid| {
        try testing.expect(found);
        try expectRow(cursor, rowid);
        found = try cursor.next();
    }
    try testing.expect(!found);
    found = try cursor.last();
    var i = rowids.len;
    while (i > 0) {
        i -= 1;
        try testing.expect(found);
        try expectRow(cursor, rowids[i]);
        found = try cursor.previous();
    }
    try testing.expect(!found);
}

test "cursor: rows are read in both directions with only the pages from the root to the leaf" {
    var fixture: Fixture = undefined;
    // Only as many pages as the depth can be borrowed.
    try fixture.init(&sound_nodes, .{ .capacity = 3 });
    defer fixture.deinit();
    var cursor = fixture.cursor(2);
    defer cursor.deinit();
    try testing.expect(!try cursor.next());
    try testing.expect(!try cursor.previous());
    try expectRows(&cursor, &sound_rowids);
    // Past the end, the cursor moves in neither direction and borrows nothing.
    try testing.expect(!try cursor.next());
    try testing.expect(!try cursor.previous());
    try testing.expectEqual(0, fixture.borrowed());
}

test "cursor: the first page can be an interior root" {
    var fixture: Fixture = undefined;
    try fixture.init(&sound_nodes, .{ .first_page = sound_nodes[0] });
    defer fixture.deinit();
    var cursor = fixture.cursor(1);
    defer cursor.deinit();
    try expectRows(&cursor, &sound_rowids);
}

test "cursor: only the first page can be an interior page with nothing but a right child" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{ .{ .leaf = &.{ 5, 7 } }, .{ .no_cells = 2 } }, .{ .first_page = .{ .no_cells = 2 } });
    defer fixture.deinit();
    {
        var cursor = fixture.cursor(1);
        defer cursor.deinit();
        try expectRows(&cursor, &.{ 5, 7 });
        try testing.expectEqual(.greater, try cursor.seek(6));
        try expectRow(&cursor, 7);
        try testing.expectEqual(.none, try cursor.seek(8));
    }
    try expectBroken(&fixture, 3);

    // A loop where the right child goes back to page 1, and pages that do not exist.
    for ([_]u32{ 0, 1, 3 }) |child| {
        errdefer std.debug.print("child {d}\n", .{child});
        var broken: Fixture = undefined;
        try broken.init(&.{.{ .leaf = &.{5} }}, .{ .first_page = .{ .no_cells = child } });
        defer broken.deinit();
        try expectBroken(&broken, 1);
    }
}

test "cursor: an empty table is one empty leaf" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{.{ .leaf = &.{} }}, .{ .first_page = .{ .leaf = &.{} } });
    defer fixture.deinit();
    for ([_]u32{ 1, 2 }) |root| {
        var cursor = fixture.cursor(root);
        defer cursor.deinit();
        try expectRows(&cursor, &.{});
        for ([_]i64{ std.math.minInt(i64), 0, std.math.maxInt(i64) }) |rowid| {
            try testing.expectEqual(.none, try cursor.seek(rowid));
        }
        try testing.expectEqual(0, fixture.borrowed());
    }
}

test "cursor: seek stops at the row or the next greater one, and moves on from there" {
    var fixture: Fixture = undefined;
    try fixture.init(&sound_nodes, .{ .capacity = 3 });
    defer fixture.deinit();
    var cursor = fixture.cursor(2);
    defer cursor.deinit();
    for (sound_rowids) |rowid| {
        for ([_]i64{ rowid -| 1, rowid, rowid +| 1 }) |wanted| {
            errdefer std.debug.print("seek {d}\n", .{wanted});
            const at = for (sound_rowids, 0..) |candidate, nth| {
                if (candidate >= wanted) break nth;
            } else unreachable;
            const expected: Found = if (sound_rowids[at] == wanted) .exact else .greater;
            try testing.expectEqual(expected, try cursor.seek(wanted));
            try expectRow(&cursor, sound_rowids[at]);
            if (at > 0) {
                try testing.expect(try cursor.previous());
                try expectRow(&cursor, sound_rowids[at - 1]);
                try testing.expect(try cursor.next());
                try expectRow(&cursor, sound_rowids[at]);
            }
            try testing.expectEqual(at + 1 < sound_rowids.len, try cursor.next());
        }
    }
    // 25 and 60 are only on interior pages.
    try testing.expectEqual(.greater, try cursor.seek(25));
    try expectRow(&cursor, 30);
    try testing.expectEqual(.greater, try cursor.seek(60));
    try expectRow(&cursor, 70);
}

test "cursor: seek past the last row finds nothing" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{
        .{ .interior = .{ .cells = &.{.{ 3, 5 }}, .right = 4 } },
        .{ .leaf = &.{5} },
        .{ .leaf = &.{7} },
    }, .{});
    defer fixture.deinit();
    var cursor = fixture.cursor(2);
    defer cursor.deinit();
    try testing.expectEqual(.none, try cursor.seek(8));
    try testing.expectEqual(0, fixture.borrowed());
}

test "cursor: turning back and forth between leaves is not taken for a loop" {
    var fixture: Fixture = undefined;
    try fixture.init(&sound_nodes, .{});
    defer fixture.deinit();
    var cursor = fixture.cursor(2);
    defer cursor.deinit();
    try testing.expectEqual(.exact, try cursor.seek(20));
    for (0..100) |_| {
        try testing.expect(try cursor.next());
        try expectRow(&cursor, 30);
        try testing.expect(try cursor.previous());
        try expectRow(&cursor, 20);
    }
}

test "cursor: a tree 20 pages deep is read and one more page is corrupt" {
    // From page 2 on, a run of interior pages whose children are both the next page. Only the last
    // one is a leaf.
    var nodes: [max_depth + 1]Node = undefined;
    var cells: [max_depth + 1][1]Node.Child = undefined;
    for (&nodes, &cells, 3..) |*node, *cell, following| {
        cell[0] = .{ @intCast(following), 5 };
        node.* = .{ .interior = .{ .cells = cell, .right = @intCast(following) } };
    }
    nodes[max_depth] = .{ .leaf = &.{5} };
    var fixture: Fixture = undefined;
    try fixture.init(&nodes, .{ .capacity = max_depth });
    defer fixture.deinit();
    {
        var sound = fixture.cursor(3);
        defer sound.deinit();
        try testing.expect(try sound.first());
        try expectRow(&sound, 5);
        try testing.expectEqual(max_depth, fixture.borrowed());
        try testing.expect(try sound.last());
        try testing.expectEqual(.exact, try sound.seek(5));
    }
    try expectBroken(&fixture, 2);
}

/// Checks that every move in the tree starting at `root` gives `error.Corrupt` and that no page
/// stays borrowed.
fn expectBroken(fixture: *Fixture, root: u32) !void {
    var cursor = fixture.cursor(root);
    defer cursor.deinit();
    try testing.expectError(error.Corrupt, countRows(&cursor, .forward));
    // Until it is placed again, the cursor does not claim to have reached the end.
    try testing.expectError(error.Corrupt, cursor.next());
    try testing.expectError(error.Corrupt, cursor.previous());
    try testing.expectError(error.Corrupt, countRows(&cursor, .backward));
}

fn countRows(cursor: *Cursor, direction: Cursor.Direction) Error!usize {
    var count: usize = 0;
    var found = try if (direction == .forward) cursor.first() else cursor.last();
    while (found) : (count += 1) found = try if (direction == .forward) cursor.next() else cursor.previous();
    return count;
}

test "cursor: loops end with an error" {
    // A page that points to itself, two pages that point to each other, a tree where only the end
    // goes back to the root, and a tree that points to the same leaf many times.
    for ([_][]const Node{
        &.{.{ .interior = .{ .cells = &.{.{ 2, 5 }}, .right = 2 } }},
        &.{
            .{ .interior = .{ .cells = &.{.{ 3, 5 }}, .right = 3 } },
            .{ .interior = .{ .cells = &.{.{ 2, 5 }}, .right = 2 } },
        },
        &.{
            .{ .interior = .{ .cells = &.{ .{ 3, 5 }, .{ 2, 6 } }, .right = 3 } },
            .{ .leaf = &.{5} },
        },
        &.{
            .{ .interior = .{ .cells = &.{ .{ 3, 5 }, .{ 3, 6 }, .{ 3, 7 } }, .right = 3 } },
            .{ .leaf = &.{5} },
        },
    }, 0..) |nodes, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        var fixture: Fixture = undefined;
        try fixture.init(nodes, .{});
        defer fixture.deinit();
        try expectBroken(&fixture, 2);
        try testing.expectEqual(0, fixture.borrowed());
    }
}

test "cursor: a loop is stopped after as many leaves as the file has pages" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{
        .{ .interior = .{ .cells = &.{ .{ 3, 5 }, .{ 3, 6 }, .{ 3, 7 }, .{ 3, 8 } }, .right = 3 } },
        .{ .leaf = &.{5} },
    }, .{});
    defer fixture.deinit();
    var cursor = fixture.cursor(2);
    defer cursor.deinit();
    try testing.expect(try cursor.first());
    for (1..3) |_| try testing.expect(try cursor.next());
    try testing.expectError(error.Corrupt, cursor.next());
}

/// A leaf with 4 rows that point to the same long content, and the 2 overflow pages of that
/// content. The file has 2048 bytes.
fn initSharedContent(fixture: *Fixture) !void {
    try fixture.init(&.{ .{ .leaf = &.{} }, .{ .leaf = &.{} }, .{ .leaf = &.{} } }, .{});
    errdefer fixture.deinit();
    // A payload of length 1030. 38 bytes stay on the page, and exactly 2 overflow pages are filled.
    const cell = "\x88\x06\x05" ++ @as([38]u8, @splat('x')) ++ "\x00\x00\x00\x03";
    const offset = test_usable_size - cell.len;
    const pointer = [_]u8{ offset >> 8, offset & 0xff };
    try fixture.file.writeAt("\x0d\x00\x00\x00\x04" ++ pointer ++ "\x00" ++ pointer ++ pointer ++ pointer ++ pointer, test_page_size);
    try fixture.file.writeAt(cell, test_page_size + offset);
    try fixture.file.writeAt("\x00\x00\x00\x04", 2 * test_page_size);
    try fixture.file.writeAt("\x00\x00\x00\x00", 3 * test_page_size);
}

fn readLen(cursor: *const Cursor) Error!usize {
    const content = try cursor.readContent(testing.allocator);
    defer content.deinit(testing.allocator);
    return content.bytes.len;
}

test "cursor: rows that share content are read only up to the size of the file" {
    var fixture: Fixture = undefined;
    try initSharedContent(&fixture);
    defer fixture.deinit();
    var cursor = fixture.cursor(2);
    defer cursor.deinit();
    // Placing the cursor again restarts the count.
    for (0..2) |_| {
        try testing.expect(try cursor.first());
        // The same row can be read any number of times.
        for (0..5) |_| try testing.expectEqual(1030, try readLen(&cursor));
        for (0..3) |_| {
            try testing.expect(try cursor.next());
            try testing.expectError(error.Corrupt, readLen(&cursor));
        }
        try testing.expect(!try cursor.next());
    }
}

test "cursor: turning back and forth between long rows is not taken for shared content" {
    var fixture: Fixture = undefined;
    try initSharedContent(&fixture);
    defer fixture.deinit();
    var cursor = fixture.cursor(2);
    defer cursor.deinit();
    try testing.expect(try cursor.first());
    try testing.expect(try cursor.next());
    // The count restarts on every change of direction.
    for (0..10) |_| {
        try testing.expect(try cursor.previous());
        try testing.expectEqual(1030, try readLen(&cursor));
        try testing.expect(try cursor.next());
        try testing.expectEqual(1030, try readLen(&cursor));
    }
}

test "cursor: a child or a root that is not a page of a table is corrupt" {
    const root: Node = .{ .interior = .{ .cells = &.{.{ 3, 5 }}, .right = 3 } };
    for ([_]Node{
        .index_leaf,
        .index_interior,
        .{ .no_cells = 4 },
        .{ .leaf = &.{} },
    }) |child| {
        errdefer std.debug.print("{t}\n", .{child});
        var fixture: Fixture = undefined;
        try fixture.init(&.{ root, child, .{ .leaf = &.{5} } }, .{ .first_page = .index_leaf });
        defer fixture.deinit();
        try expectBroken(&fixture, 2);
        // Of these four, only the empty leaf is valid when it is a root.
        if (child != .leaf) try expectBroken(&fixture, 3);
        for ([_]u32{ 0, 1, 5 }) |number_outside| try expectBroken(&fixture, number_outside);
        try testing.expectEqual(0, fixture.borrowed());
    }
    // The child number is a page that does not exist, or page 1.
    for ([_]u32{ 0, 1, 4, std.math.maxInt(u32) }) |child| {
        errdefer std.debug.print("child {d}\n", .{child});
        var fixture: Fixture = undefined;
        const nodes = [_]Node{
            .{ .interior = .{ .cells = &.{.{ child, 5 }}, .right = child } },
            .{ .leaf = &.{5} },
        };
        try fixture.init(&nodes, .{ .first_page = .{ .leaf = &.{5} } });
        defer fixture.deinit();
        try expectBroken(&fixture, 2);
    }
}

test "cursor: seek does not stop at a smaller row of a tree out of order" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{
        .{ .interior = .{ .cells = &.{.{ 3, 50 }}, .right = 4 } },
        .{ .leaf = &.{10} },
        .{ .leaf = &.{ 1, 60 } },
    }, .{});
    defer fixture.deinit();
    var cursor = fixture.cursor(2);
    defer cursor.deinit();
    try testing.expectError(error.Corrupt, cursor.seek(20));
}

test "cursor: any broken bytes end with rows or an error" {
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    var broken: usize = 0;
    for (0..3_000) |round| {
        errdefer std.debug.print("round {d}\n", .{round});
        var fixture: Fixture = undefined;
        try fixture.init(&sound_nodes, .{});
        defer fixture.deinit();
        for (0..random.intRangeAtMost(usize, 1, 4)) |_| {
            // Aim at the edges of the page, where the header and the cells are.
            const page = random.intRangeAtMost(u64, 1, sound_nodes.len);
            const at = if (random.boolean()) random.uintLessThan(u64, 20) else random.intRangeLessThan(u64, 460, test_usable_size);
            const value = if (random.boolean()) random.uintAtMost(u8, 12) else random.int(u8);
            try fixture.file.writeAt(&.{value}, page * test_page_size + at);
        }
        var cursor = fixture.cursor(2);
        defer cursor.deinit();
        for ([_]Cursor.Direction{ .forward, .backward }) |direction| {
            if (countRows(&cursor, direction)) |_| {} else |err| {
                try testing.expectEqual(error.Corrupt, err);
                broken += 1;
            }
            try testing.expectEqual(0, fixture.borrowed());
        }
        const wanted = random.intRangeAtMost(i64, -20, 100);
        if (cursor.seek(wanted)) |found| {
            if (found != .none) try testing.expect(cursor.currentRowid() >= wanted);
        } else |err| try testing.expectEqual(error.Corrupt, err);
    }
    try testing.expect(broken > 100);
}

test "cursor: a failed read is reported until the cursor is placed again" {
    // There are 5 leaves and 3 interior pages. All of them fit in the cache, so there are 8 reads.
    for (1..sound_nodes.len + 1) |fail_read| {
        errdefer std.debug.print("read {d}\n", .{fail_read});
        var fixture: Fixture = undefined;
        try fixture.init(&sound_nodes, .{ .fail_read = fail_read });
        defer fixture.deinit();
        var cursor = fixture.cursor(2);
        defer cursor.deinit();
        try testing.expectError(error.InputOutput, countRows(&cursor, .forward));
        try testing.expectError(error.InputOutput, cursor.next());
        try testing.expectEqual(0, fixture.borrowed());
        try expectRows(&cursor, &sound_rowids);
    }
}

test "cursor: too small a cache is reported" {
    var fixture: Fixture = undefined;
    try fixture.init(&sound_nodes, .{ .capacity = 2 });
    defer fixture.deinit();
    var cursor = fixture.cursor(2);
    defer cursor.deinit();
    try testing.expectError(error.CacheFull, cursor.first());
    try testing.expectEqual(0, fixture.borrowed());
}
