//! Walks the tree of an index and reads its items in the order they are stored in the tree.
//! `WITHOUT ROWID` tables are stored in trees of the same form.
//!
//! Cells of interior pages hold items too. The order is, for each cell, everything under its left
//! child and then the item of the cell, and finally everything under the right child. Values are
//! not compared, so a wrong order is not noticed. Changes made to the file by other connections
//! during the read are not considered.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Cell = @import("tree_page.zig").Cell;
const overflow = @import("overflow.zig");
const Pager = @import("pager.zig").Pager;
const Path = @import("tree_path.zig").Path;
const tree_fixture = @import("tree_fixture.zig");
const tree_path = @import("tree_path.zig");
const testing = std.testing;

/// A broken tree gives `error.Corrupt`.
pub const Error = tree_path.Error;

/// Points to one item of an index. A new cursor points to no item.
///
/// Only the page of the current item and the pages from the root to it are kept borrowed. Nothing
/// is borrowed while the cursor points to no item. To move, the cache of the `Pager` needs room for
/// as many pages as the tree is deep, and to read overflowing content, one more page. Call `deinit`
/// when done.
pub const IndexCursor = struct {
    /// The bottom level is the page that has the current item. The levels above it are inside their
    /// child at `index`.
    path: Path,

    /// `usable_size` is the value of `Header.usableSize`. `root` is the number of the root page of
    /// an index or a `WITHOUT ROWID` table.
    pub fn init(pager: *Pager, usable_size: u32, root: u32) IndexCursor {
        return .{ .path = .{ .pager = pager, .usable_size = usable_size, .root = root, .kind = .index } };
    }

    /// Returns the borrowed pages. Call it before the `Pager` is freed.
    pub fn deinit(self: *IndexCursor) void {
        self.path.reset(.none);
        self.* = undefined;
    }

    /// Moves to the first item. Returns false if there are no items.
    pub fn first(self: *IndexCursor) Error!bool {
        return self.path.settle(self.start());
    }

    /// Moves to the next item. Past the end, returns false and the cursor points to no item. If it
    /// already points to no item, returns false without moving.
    pub fn next(self: *IndexCursor) Error!bool {
        if (!try self.path.isPlaced()) return false;
        return self.path.settle(self.advance());
    }

    /// The whole content of the current item. Can be called only while the cursor points to an
    /// item. Call `Content.deinit` when done with it. Content that fits in one page is not copied
    /// but points into the tree page, so it is valid only until the cursor moves.
    pub fn readContent(self: *const IndexCursor, gpa: Allocator) Error!overflow.Content {
        return self.path.readContent(gpa);
    }

    fn start(self: *IndexCursor) Error!?Cell {
        self.path.restart();
        try self.descend(self.path.root);
        // Only the root of an index without items is an empty leaf.
        if (self.path.top().tree.cell_count == 0) return null;
        return try self.path.readCell();
    }

    fn advance(self: *IndexCursor) Error!?Cell {
        const level = self.path.top();
        level.index += 1;
        if (!level.tree.kind.isLeaf()) {
            // After an item of an interior page comes the start of the child to its right.
            try self.descend(try level.child());
            return try self.path.readCell();
        }
        // At the end of a leaf, go up to the item that has this leaf under its left child. A level
        // reached from its right child has no items left.
        while (self.path.top().index == self.path.top().tree.cell_count) {
            self.path.pop();
            if (self.path.depth == 0) return null;
        }
        return try self.path.readCell();
    }

    /// Goes down from `page_number` to the leftmost leaf.
    fn descend(self: *IndexCursor, page_number: u32) Error!void {
        try self.path.push(page_number);
        while (!self.path.top().tree.kind.isLeaf()) try self.path.push(try self.path.top().child());
    }
};

const Fixture = tree_fixture.Fixture;
const Node = tree_fixture.Node;
const max_depth = tree_path.max_depth;

/// A tree of depth 3 with page 2 as its root. c, f, g, and j are only on interior pages.
const sound_nodes = [_]Node{
    .{ .index_branch = .{ .cells = &.{.{ 3, "g" }}, .right = 4 } },
    .{ .index_branch = .{ .cells = &.{ .{ 5, "c" }, .{ 6, "f" } }, .right = 7 } },
    .{ .index_branch = .{ .cells = &.{.{ 8, "j" }}, .right = 9 } },
    .{ .index_items = &.{ "a", "b" } },
    .{ .index_items = &.{ "d", "e" } },
    .{ .index_items = &.{"ff"} },
    .{ .index_items = &.{ "h", "i" } },
    .{ .index_items = &.{ "k", "", "l" } },
};
const sound_items = [_][]const u8{ "a", "b", "c", "d", "e", "f", "ff", "g", "h", "i", "j", "k", "", "l" };

fn expectItems(cursor: *IndexCursor, items: []const []const u8) !void {
    var found = try cursor.first();
    for (items) |item| {
        try testing.expect(found);
        // Content that fits in one page is read without copying.
        const content = try cursor.readContent(testing.failing_allocator);
        defer content.deinit(testing.failing_allocator);
        try testing.expectEqualStrings(item, content.bytes);
        found = try cursor.next();
    }
    try testing.expect(!found);
}

fn countItems(cursor: *IndexCursor) Error!usize {
    var count: usize = 0;
    var found = try cursor.first();
    while (found) : (count += 1) found = try cursor.next();
    return count;
}

/// Checks that the tree starting at `root` gives `error.Corrupt` and that no page stays borrowed.
fn expectBroken(fixture: *Fixture, root: u32) !void {
    var cursor = fixture.indexCursor(root);
    defer cursor.deinit();
    try testing.expectError(error.Corrupt, countItems(&cursor));
    // Until it is placed again, the cursor does not claim to have reached the end.
    try testing.expectError(error.Corrupt, cursor.next());
    try testing.expectEqual(0, fixture.borrowed());
}

test "index cursor: items of leaves and interior pages are read in tree order" {
    var fixture: Fixture = undefined;
    // Only as many pages as the depth can be borrowed.
    try fixture.init(&sound_nodes, .{ .capacity = 3 });
    defer fixture.deinit();
    var cursor = fixture.indexCursor(2);
    defer cursor.deinit();
    try testing.expect(!try cursor.next());
    // The second time goes back to the start and reads again.
    for (0..2) |_| try expectItems(&cursor, &sound_items);
    // Past the end, the cursor does not move and borrows nothing.
    try testing.expect(!try cursor.next());
    try testing.expectEqual(0, fixture.borrowed());
}

test "index cursor: an empty index is one empty leaf" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{.index_leaf}, .{});
    defer fixture.deinit();
    var cursor = fixture.indexCursor(2);
    defer cursor.deinit();
    try expectItems(&cursor, &.{});
    try testing.expectEqual(0, fixture.borrowed());
}

test "index cursor: a tree 20 pages deep is read and one more page is corrupt" {
    // From page 2 on, a run of interior pages. The left child is the next page, and the right child
    // is the last leaf.
    var nodes: [max_depth + 1]Node = undefined;
    var cells: [max_depth][1]Node.Item = undefined;
    for (nodes[0..max_depth], &cells, 3..) |*node, *cell, following| {
        cell[0] = .{ @intCast(following), "x" };
        node.* = .{ .index_branch = .{ .cells = cell, .right = max_depth + 2 } };
    }
    nodes[max_depth] = .{ .index_items = &.{"y"} };
    var fixture: Fixture = undefined;
    try fixture.init(&nodes, .{ .capacity = max_depth });
    defer fixture.deinit();
    {
        var sound = fixture.indexCursor(3);
        defer sound.deinit();
        try testing.expect(try sound.first());
        try testing.expectEqual(max_depth, fixture.borrowed());
        // 20 items on leaves and 19 on interior pages.
        try testing.expectEqual(2 * max_depth - 1, try countItems(&sound));
    }
    try expectBroken(&fixture, 2);
}

test "index cursor: loops end with an error" {
    // A page that points to itself, two pages that point to each other, a tree where only the end
    // goes back to the root, and a tree that points to the same leaf many times.
    for ([_][]const Node{
        &.{.{ .index_branch = .{ .cells = &.{.{ 2, "a" }}, .right = 2 } }},
        &.{
            .{ .index_branch = .{ .cells = &.{.{ 3, "a" }}, .right = 3 } },
            .{ .index_branch = .{ .cells = &.{.{ 2, "a" }}, .right = 2 } },
        },
        &.{
            .{ .index_branch = .{ .cells = &.{.{ 3, "b" }}, .right = 2 } },
            .{ .index_items = &.{"a"} },
        },
        &.{
            .{ .index_branch = .{ .cells = &.{ .{ 3, "a" }, .{ 3, "b" }, .{ 3, "c" } }, .right = 3 } },
            .{ .index_items = &.{"a"} },
        },
    }, 0..) |nodes, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        var fixture: Fixture = undefined;
        try fixture.init(nodes, .{});
        defer fixture.deinit();
        try expectBroken(&fixture, 2);
    }
}

test "index cursor: a child or a root that is not a page of an index is corrupt" {
    const root: Node = .{ .index_branch = .{ .cells = &.{.{ 4, "b" }}, .right = 3 } };
    for ([_]Node{
        .{ .leaf = &.{5} },
        .{ .interior = .{ .cells = &.{.{ 4, 5 }}, .right = 4 } },
        .index_interior,
        .index_leaf,
    }) |child| {
        errdefer std.debug.print("{t}\n", .{child});
        var fixture: Fixture = undefined;
        try fixture.init(&.{ root, child, .{ .index_items = &.{"a"} } }, .{ .first_page = .{ .index_items = &.{"a"} } });
        defer fixture.deinit();
        try expectBroken(&fixture, 2);
        // Of these four, only the empty leaf is valid when it is a root.
        if (child != .index_leaf) try expectBroken(&fixture, 3);
        // Page 1 is never the root of an index, even if its kind matches.
        for ([_]u32{ 0, 1, 5 }) |number_outside| try expectBroken(&fixture, number_outside);
    }
    // The child number is a page that does not exist, or page 1.
    for ([_]u32{ 0, 1, 4, std.math.maxInt(u32) }) |child| {
        errdefer std.debug.print("child {d}\n", .{child});
        for ([_]Node{
            .{ .index_branch = .{ .cells = &.{.{ child, "b" }}, .right = 3 } },
            .{ .index_branch = .{ .cells = &.{.{ 3, "b" }}, .right = child } },
        }) |node| {
            var fixture: Fixture = undefined;
            try fixture.init(&.{ node, .{ .index_items = &.{"a"} } }, .{ .first_page = .{ .index_items = &.{"a"} } });
            defer fixture.deinit();
            try expectBroken(&fixture, 2);
        }
    }
}

test "index cursor: any broken bytes end with items or an error" {
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    var broken: usize = 0;
    for (0..3_000) |round| {
        errdefer std.debug.print("round {d}\n", .{round});
        var fixture: Fixture = undefined;
        try fixture.init(&sound_nodes, .{ .capacity = max_depth + 1 });
        defer fixture.deinit();
        for (0..random.intRangeAtMost(usize, 1, 4)) |_| {
            // Aim at the edges of the page, where the header and the cells are.
            const page = random.intRangeAtMost(u64, 1, sound_nodes.len);
            const at = if (random.boolean()) random.uintLessThan(u64, 20) else random.intRangeLessThan(u64, 480, tree_fixture.test_usable_size);
            const value = if (random.boolean()) random.uintAtMost(u8, 12) else random.int(u8);
            try fixture.file.writeAt(&.{value}, page * tree_fixture.test_page_size + at);
        }
        var cursor = fixture.indexCursor(2);
        defer cursor.deinit();
        if (readAll(&cursor)) |_| {} else |err| {
            try testing.expectEqual(error.Corrupt, err);
            broken += 1;
        }
    }
    try testing.expect(broken > 100);
}

/// Goes to the end, reading the content too.
fn readAll(cursor: *IndexCursor) Error!void {
    var found = try cursor.first();
    while (found) : (found = try cursor.next()) {
        const content = try cursor.readContent(testing.allocator);
        content.deinit(testing.allocator);
    }
}

test "index cursor: a failed read is reported until the cursor is placed again" {
    // Everything fits in the cache, so there are as many reads as pages.
    for (1..sound_nodes.len + 1) |fail_read| {
        errdefer std.debug.print("read {d}\n", .{fail_read});
        var fixture: Fixture = undefined;
        try fixture.init(&sound_nodes, .{ .fail_read = fail_read });
        defer fixture.deinit();
        var cursor = fixture.indexCursor(2);
        defer cursor.deinit();
        try testing.expectError(error.InputOutput, countItems(&cursor));
        try testing.expectError(error.InputOutput, cursor.next());
        try testing.expectEqual(0, fixture.borrowed());
        try expectItems(&cursor, &sound_items);
    }
}

test "index cursor: too small a cache is reported" {
    var fixture: Fixture = undefined;
    try fixture.init(&sound_nodes, .{ .capacity = 2 });
    defer fixture.deinit();
    var cursor = fixture.indexCursor(2);
    defer cursor.deinit();
    try testing.expectError(error.CacheFull, cursor.first());
    try testing.expectEqual(0, fixture.borrowed());
}
