//! Walks the tree of an index in both directions, and finds items by their first values.
//! `WITHOUT ROWID` tables are stored in trees of the same form.
//!
//! Cells of interior pages hold items too. The order is, for each cell, everything under its left
//! child and then the item of the cell, and finally everything under the right child. A walk does
//! not compare values, so it does not notice a wrong order. In a tree with a wrong order, a search
//! can miss items, but it ends. Changes made to the file by other connections during the read are
//! not considered.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Cell = @import("tree_page.zig").Cell;
const Collation = @import("compare.zig").Collation;
const Field = @import("record.zig").Field;
const Fields = @import("record.zig").Fields;
const max_varint_len = @import("number.zig").max_varint_len;
const Order = std.math.Order;
const orderValues = @import("compare.zig").order;
const overflow = @import("overflow.zig");
const Pager = @import("pager.zig").Pager;
const Path = @import("tree_path.zig").Path;
const Payload = @import("tree_page.zig").Payload;
const PieceOrder = @import("compare.zig").PieceOrder;
const tree_fixture = @import("tree_fixture.zig");
const tree_path = @import("tree_path.zig");
const TreePage = @import("tree_page.zig").TreePage;
const Value = @import("record.zig").Value;
const testing = std.testing;

/// A broken tree gives `error.Corrupt`.
pub const Error = tree_path.Error;

/// How the items are ordered by one of their values.
pub const Term = struct {
    collation: Collation = .binary,
    /// Then NULL comes last.
    is_descending: bool = false,
};

/// Where to go among the items whose first values are equal to the ones searched for.
pub const Bound = enum {
    /// To the first of them. If there are none, to the first item that comes after where they would be.
    first,
    /// To the first item that comes after all of them.
    after,
};

/// Where an item is in the file. It stays there as long as the file does not change.
pub const ItemPlace = struct {
    page: u32,
    /// Which cell of the page it is, counting from 0.
    cell: u32,
};

/// Points to one item of an index. A new cursor points to no item.
///
/// Only the page of the current item and the pages from the root to it are kept borrowed. Nothing
/// is borrowed while the cursor points to no item. To move, the cache of the `Pager` needs room for
/// as many pages as the tree is deep, and to read or compare overflowing content, one more page.
/// Call `deinit` when done.
pub const IndexCursor = struct {
    /// The bottom level is the page that has the current item. The levels above it are inside their
    /// child at `index`.
    path: Path,
    direction: Direction = .forward,

    const Direction = enum { forward, backward };

    /// What `seek` looks for.
    const Target = struct { terms: []const Term, values: []const Value, bound: Bound };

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

    /// Moves to the last item. Returns false if there are no items.
    pub fn last(self: *IndexCursor) Error!bool {
        return self.path.settle(self.startLast());
    }

    /// Moves to the place that `bound` gives for the items that start with `values`. Returns false
    /// if there is no item there or after it, and then the cursor points to no item.
    ///
    /// `terms` tells how the tree is ordered, from its first value on. There can be fewer `values`
    /// than `terms`, but not more. They are compared as they are, so convert them by the affinity
    /// of the column first. Text is in the encoding of the file, and in a UTF-16 file only
    /// `.binary` gives the order of sqlite3.
    ///
    /// Reads one page for each level of the tree, and the overflow pages of the items it compares
    /// only as far as they matter. Nothing is allocated except pages in the cache of the `Pager`.
    /// An item with fewer values than `values` gives `error.Corrupt`.
    pub fn seek(self: *IndexCursor, terms: []const Term, values: []const Value, bound: Bound) Error!bool {
        std.debug.assert(values.len <= terms.len);
        return self.path.settle(self.search(.{ .terms = terms[0..values.len], .values = values, .bound = bound }));
    }

    /// Moves to the next item. Past the end, returns false and the cursor points to no item. If it
    /// already points to no item, returns false without moving.
    pub fn next(self: *IndexCursor) Error!bool {
        return self.step(.forward);
    }

    /// Moves to the previous item. Otherwise the same as `next`.
    pub fn previous(self: *IndexCursor) Error!bool {
        return self.step(.backward);
    }

    /// The whole content of the current item. Can be called only while the cursor points to an
    /// item. Call `Content.deinit` when done with it. Content that fits in one page is not copied
    /// but points into the tree page, so it is valid only until the cursor moves.
    pub fn readContent(self: *const IndexCursor, gpa: Allocator) Error!overflow.Content {
        return self.path.readContent(gpa);
    }

    /// Whether the current item is one of those that `seek` looks for with the same `terms` and `values`. Can
    /// be called only while the cursor points to an item.
    pub fn startsWith(self: *const IndexCursor, terms: []const Term, values: []const Value) Error!bool {
        std.debug.assert(values.len <= terms.len);
        const reader = try self.path.contentReader();
        return try self.orderItem(reader.payload, terms[0..values.len], values) == .eq;
    }

    /// Whether the current item comes before the place that `seek` moves to with the same arguments. Can be called
    /// only while the cursor points to an item.
    pub fn isBefore(self: *const IndexCursor, terms: []const Term, values: []const Value, bound: Bound) Error!bool {
        std.debug.assert(values.len <= terms.len);
        const reader = try self.path.contentReader();
        return isBeforeBound(try self.orderItem(reader.payload, terms[0..values.len], values), bound);
    }

    /// The rowid at the end of the current item, which comes after `key_len` other values. Can be called only
    /// while the cursor points to an item, and only for an index of a table with rowids. An item in another
    /// form gives `error.Corrupt`.
    pub fn readRowid(self: *const IndexCursor, key_len: usize) Error!i64 {
        const reader = try self.path.contentReader();
        var fields: ItemFields = undefined;
        try fields.init(reader);
        for (0..key_len) |_| _ = try fields.next() orelse return error.Corrupt;
        const field = try fields.next() orelse return error.Corrupt;
        if (try fields.next() != null) return error.Corrupt;
        var buffer: [8]u8 = undefined;
        if (field.len > buffer.len) return error.Corrupt;
        const bytes = buffer[0..field.len];
        try reader.readRange(bytes, @intCast(field.offset));
        return switch (try field.decode(bytes)) {
            .integer => |integer| integer,
            .null, .real, .text, .blob => error.Corrupt,
        };
    }

    /// Reads some values of the current item. `places` has one entry for each value that the item has: where it goes in `values`, or
    /// null if it is not needed. `arena` owns the texts and blobs. Can be called only while the cursor points to an item. An item
    /// with more or fewer values gives `error.Corrupt`.
    pub fn readValues(self: *const IndexCursor, arena: Allocator, places: []const ?usize, values: []Value) Error!void {
        const reader = try self.path.contentReader();
        var fields: ItemFields = undefined;
        try fields.init(reader);
        var contents = reader.forward();
        for (places) |place| {
            const field = try fields.next() orelse return error.Corrupt;
            const at = place orelse continue;
            const bytes = try arena.alloc(u8, field.len);
            try contents.read(bytes, @intCast(field.offset));
            values[at] = try field.decode(bytes);
        }
        if (try fields.next() != null) return error.Corrupt;
    }

    /// Where the current item is, for `goTo`. Can be called only while the cursor points to an item.
    pub fn itemPlace(self: *const IndexCursor) ItemPlace {
        const level = &self.path.levels[self.path.depth - 1];
        return .{ .page = level.page.number, .cell = @intCast(level.index) };
    }

    /// Moves to the item at a place that `itemPlace` gave, and borrows only its page. The pages above that are not known then, so the cursor can read
    /// the item, but not move to the next or previous one.
    pub fn goTo(self: *IndexCursor, wanted: ItemPlace) Error!void {
        self.restart(.forward);
        _ = try self.path.settle(self.cellAt(wanted));
    }

    fn cellAt(self: *IndexCursor, wanted: ItemPlace) Error!?Cell {
        try self.path.push(wanted.page);
        self.path.top().index = wanted.cell;
        return try self.path.readCell();
    }

    /// The length of the whole content of the current item, which fits in the file. Can be called only while the cursor points to
    /// an item.
    pub fn contentLen(self: *const IndexCursor) Error!usize {
        return (try self.path.contentReader()).payload.len;
    }

    /// How many overflow pages the current item has. Can be called only while the cursor points to an item.
    pub fn overflowPageCount(self: *const IndexCursor) Error!usize {
        return (try self.path.contentReader()).page_count;
    }

    fn step(self: *IndexCursor, direction: Direction) Error!bool {
        if (!try self.path.isPlaced()) return false;
        if (self.direction != direction) {
            self.direction = direction;
            self.path.turn();
        }
        return self.path.settle(switch (direction) {
            .forward => self.advance(),
            .backward => self.retreat(),
        });
    }

    fn start(self: *IndexCursor) Error!?Cell {
        self.restart(.forward);
        try self.descendFirst(self.path.root);
        // Only the root of an index without items is an empty leaf.
        if (self.path.top().tree.cell_count == 0) return null;
        return try self.path.readCell();
    }

    fn startLast(self: *IndexCursor) Error!?Cell {
        self.restart(.backward);
        try self.descendLast(self.path.root);
        return self.climbBack();
    }

    fn restart(self: *IndexCursor, direction: Direction) void {
        self.path.restart();
        self.direction = direction;
    }

    fn advance(self: *IndexCursor) Error!?Cell {
        const level = self.path.top();
        level.index += 1;
        if (level.tree.kind.isLeaf()) return self.climb();
        // After an item of an interior page comes the start of the child to its right.
        try self.descendFirst(try level.child());
        return try self.path.readCell();
    }

    fn retreat(self: *IndexCursor) Error!?Cell {
        const level = self.path.top();
        // Before an item of an interior page comes the end of its left child.
        if (!level.tree.kind.isLeaf()) try self.descendLast(try level.child());
        return self.climbBack();
    }

    /// The item at `index` of the bottom level. At the end of a leaf, goes up to the item that has
    /// this leaf under its left child. A level reached from its right child has no items left.
    fn climb(self: *IndexCursor) Error!?Cell {
        while (self.path.top().index == self.path.top().tree.cell_count) {
            self.path.pop();
            if (self.path.depth == 0) return null;
        }
        return try self.path.readCell();
    }

    /// The item before `index` of the bottom level. At the start of a leaf, goes up to the item
    /// that has this leaf under the child to its right.
    fn climbBack(self: *IndexCursor) Error!?Cell {
        while (self.path.top().index == 0) {
            self.path.pop();
            if (self.path.depth == 0) return null;
        }
        self.path.top().index -= 1;
        return try self.path.readCell();
    }

    /// Goes down from `page_number` to the start of the leftmost leaf.
    fn descendFirst(self: *IndexCursor, page_number: u32) Error!void {
        try self.path.push(page_number);
        while (!self.path.top().tree.kind.isLeaf()) try self.path.push(try self.path.top().child());
    }

    /// Goes down from `page_number` to the rightmost leaf. Its `index` becomes `cell_count`.
    fn descendLast(self: *IndexCursor, page_number: u32) Error!void {
        var child = page_number;
        while (true) {
            try self.path.push(child);
            const level = self.path.top();
            level.index = level.tree.cell_count;
            if (level.tree.kind.isLeaf()) return;
            child = try level.child();
        }
    }

    fn search(self: *IndexCursor, target: Target) Error!?Cell {
        self.restart(.forward);
        var child = self.path.root;
        while (true) {
            try self.path.push(child);
            const level = self.path.top();
            level.index = try self.findCell(level.tree, target);
            if (level.tree.kind.isLeaf()) break;
            // Equal items can be under the left child too, so go down even if the cell has the values.
            child = try level.child();
        }
        // Every cell that this can stop at was compared, so even in a tree with a wrong order, the
        // item found is not before the target.
        return self.climb();
    }

    /// The first cell that is not before the target, or `cell_count` if there is none.
    fn findCell(self: *IndexCursor, tree: TreePage, target: Target) Error!usize {
        var low: usize = 0;
        var high: usize = tree.cell_count;
        while (low < high) {
            const middle = low + (high - low) / 2;
            const payload = switch (try tree.cell(middle)) {
                inline .index_interior, .index_leaf => |cell| cell.payload,
                .table_interior, .table_leaf => unreachable, // Refused by `Path.push`.
            };
            const by_values = try self.orderItem(payload, target.terms, target.values);
            if (isBeforeBound(by_values, target.bound)) low = middle + 1 else high = middle;
        }
        return low;
    }

    /// Whether an item comes before `bound`, if `by_values` is what `orderItem` gives for it and the same values.
    fn isBeforeBound(by_values: Order, bound: Bound) bool {
        return switch (by_values) {
            .lt => true,
            .eq => bound == .after,
            .gt => false,
        };
    }

    /// Whether an item comes before the items that start with `values`, after them, or is one of
    /// them. Reads the item only as far as it takes to tell.
    fn orderItem(self: *const IndexCursor, payload: Payload, terms: []const Term, values: []const Value) Error!Order {
        const reader: overflow.PayloadReader = try .init(self.path.pager, self.path.usable_size, payload);
        var fields: ItemFields = undefined;
        try fields.init(reader);
        // The serial types and the values are in different places, and each are read in order.
        var contents = reader.forward();
        for (terms, values) |term, value| {
            const field = try fields.next() orelse return error.Corrupt;
            const by_value = try orderField(&contents, field, value, term.collation);
            if (by_value != .eq) return if (term.is_descending) by_value.invert() else by_value;
        }
        return .eq;
    }

    /// The same as `compare.order` for the value at `field` and `value`.
    fn orderField(contents: *overflow.RangeReader, field: Field, value: Value, collation: Collation) Error!Order {
        var buffer: [256]u8 = undefined;
        // Without its bytes, a text or a blob still has its type. Everything else is short.
        const is_short = field.serial_type < 12;
        const bytes = buffer[0..if (is_short) field.len else 0];
        try contents.read(bytes, @intCast(field.offset));
        const stored = try field.decode(bytes);
        var pieces: PieceOrder = switch (stored) {
            .text => if (value == .text) .init(field.len, value.text, collation) else return orderValues(stored, value, collation),
            .blob => if (value == .blob) .init(field.len, value.blob, .binary) else return orderValues(stored, value, collation),
            .null, .integer, .real => return orderValues(stored, value, collation),
        };
        const local_len = contents.source.payload.local.len;
        while (pieces.added_len < pieces.needed_len) {
            const offset = field.offset + pieces.added_len;
            const len = @min(buffer.len, pieces.needed_len - pieces.added_len);
            // Most often the part on the tree page is enough, so do not read past it in the same piece.
            const piece = buffer[0..if (offset < local_len) @min(len, local_len - offset) else len];
            try contents.read(piece, @intCast(offset));
            if (pieces.add(piece)) |found| return found;
        }
        return pieces.end();
    }
};

/// Finds the values of an item one by one, and reads its header only as far as that takes. Nothing is
/// allocated.
const ItemFields = struct {
    types: overflow.RangeReader,
    /// Holds a part of the header. With many columns, the header can overflow too.
    buffer: [64]u8,
    header_len: usize,
    /// How much of the header was read.
    read_len: usize,
    /// Points into `buffer`.
    fields: Fields,

    /// `self` must not be moved while in use.
    fn init(self: *ItemFields, reader: overflow.PayloadReader) Error!void {
        const payload_len = reader.payload.len;
        self.types = reader.forward();
        const head = self.buffer[0..@min(self.buffer.len, payload_len)];
        try self.types.read(head, 0);
        self.header_len = try Fields.headerLen(head, payload_len);
        self.read_len = @min(head.len, self.header_len);
        self.fields = try .init(head[0..self.read_len], payload_len);
        self.fields.offset = self.header_len;
    }

    /// The same as `Fields.next`.
    fn next(self: *ItemFields) Error!?Field {
        // `Fields.next` takes the end of `types` for the end of the header, so one serial type
        // must not use up all of them before that.
        if (self.fields.types.len <= max_varint_len and self.read_len < self.header_len) {
            const kept_len = self.fields.types.len;
            @memmove(self.buffer[0..kept_len], self.fields.types);
            const more = self.buffer[kept_len..][0..@min(self.buffer.len - kept_len, self.header_len - self.read_len)];
            try self.types.read(more, @intCast(self.read_len));
            self.read_len += more.len;
            self.fields.types = self.buffer[0 .. kept_len + more.len];
        }
        return self.fields.next();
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

test "index cursor: an item is found again by its place" {
    var fixture: Fixture = undefined;
    try fixture.init(&sound_nodes, .{ .capacity = 3 });
    defer fixture.deinit();
    var cursor = fixture.indexCursor(2);
    defer cursor.deinit();
    var places: [sound_items.len]ItemPlace = undefined;
    for (&places, 0..) |*place, i| {
        try testing.expect(try if (i == 0) cursor.first() else cursor.next());
        place.* = cursor.itemPlace();
    }
    // Twice, which is more often than the leaves of the tree can be read in one walk.
    for (0..2) |_| for (0..places.len) |i| {
        const at = (i * 5 + 3) % places.len;
        try cursor.goTo(places[at]);
        const content = try cursor.readContent(testing.failing_allocator);
        defer content.deinit(testing.failing_allocator);
        try testing.expectEqualStrings(sound_items[at], content.bytes);
        try testing.expectEqual(1, fixture.borrowed());
    };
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

/// A record of one integer from 0 to 127.
fn one(comptime integer: u8) []const u8 {
    return &.{ 2, 1, integer };
}

/// The items are 1, 3, 3, 5, 5, 5, 5, 5, 5, 7, and 9. The 5 is on three leaves and on both levels
/// above them.
const ordered_nodes = [_]Node{
    .{ .index_branch = .{ .cells = &.{.{ 3, one(5) }}, .right = 4 } },
    .{ .index_branch = .{ .cells = &.{ .{ 5, one(3) }, .{ 6, one(5) } }, .right = 7 } },
    .{ .index_branch = .{ .cells = &.{.{ 8, one(7) }}, .right = 9 } },
    .{ .index_items = &.{ one(1), one(3) } },
    .{ .index_items = &.{one(5)} },
    .{ .index_items = &.{one(5)} },
    .{ .index_items = &.{ one(5), one(5) } },
    .{ .index_items = &.{one(9)} },
};
const ordered_integers = [_]i64{ 1, 3, 3, 5, 5, 5, 5, 5, 5, 7, 9 };

fn expectInteger(expected: i64, cursor: *const IndexCursor) !void {
    const content = try cursor.readContent(testing.failing_allocator);
    defer content.deinit(testing.failing_allocator);
    try testing.expectEqualSlices(u8, &.{ 2, 1, @intCast(expected) }, content.bytes);
}

fn seekInteger(cursor: *IndexCursor, integer: i64, bound: Bound) Error!bool {
    return cursor.seek(&.{.{}}, &.{.{ .integer = integer }}, bound);
}

test "index cursor: items are read from the last to the first" {
    var fixture: Fixture = undefined;
    // Only as many pages as the depth can be borrowed.
    try fixture.init(&sound_nodes, .{ .capacity = 3 });
    defer fixture.deinit();
    var cursor = fixture.indexCursor(2);
    defer cursor.deinit();
    try testing.expect(!try cursor.previous());
    for (0..2) |_| {
        var found = try cursor.last();
        for (0..sound_items.len) |i| {
            try testing.expect(found);
            const content = try cursor.readContent(testing.failing_allocator);
            defer content.deinit(testing.failing_allocator);
            try testing.expectEqualStrings(sound_items[sound_items.len - 1 - i], content.bytes);
            found = try cursor.previous();
        }
        try testing.expect(!found);
        try testing.expect(!try cursor.next());
        try testing.expectEqual(0, fixture.borrowed());
    }
}

test "index cursor: seek finds both ends of equal items on several pages, and moves on from there" {
    for (0..11) |integer| for (std.enums.values(Bound)) |bound| {
        errdefer std.debug.print("{t} of {d}\n", .{ bound, integer });
        var fixture: Fixture = undefined;
        try fixture.init(&ordered_nodes, .{ .capacity = 3 });
        defer fixture.deinit();
        var cursor = fixture.indexCursor(2);
        defer cursor.deinit();
        const at = for (ordered_integers, 0..) |candidate, i| {
            if (candidate > integer or (candidate == integer and bound == .first)) break i;
        } else ordered_integers.len;

        try testing.expectEqual(at < ordered_integers.len, try seekInteger(&cursor, @intCast(integer), bound));
        // One page for each level.
        try testing.expectEqual(3, fixture.fault.count);
        if (at == ordered_integers.len) {
            try testing.expectEqual(0, fixture.borrowed());
            continue;
        }
        try expectInteger(ordered_integers[at], &cursor);
        for (ordered_integers[at + 1 ..]) |following| {
            try testing.expect(try cursor.next());
            try expectInteger(following, &cursor);
        }
        try testing.expect(!try cursor.next());

        _ = try seekInteger(&cursor, @intCast(integer), bound);
        for (0..at) |i| {
            try testing.expect(try cursor.previous());
            try expectInteger(ordered_integers[at - 1 - i], &cursor);
        }
        try testing.expect(!try cursor.previous());
    };
}

test "index cursor: seek and last find nothing in an empty index" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{.index_leaf}, .{});
    defer fixture.deinit();
    var cursor = fixture.indexCursor(2);
    defer cursor.deinit();
    try testing.expect(!try cursor.last());
    for (std.enums.values(Bound)) |bound| {
        try testing.expect(!try seekInteger(&cursor, 1, bound));
        try testing.expect(!try cursor.seek(&.{}, &.{}, bound));
    }
    try testing.expectEqual(0, fixture.borrowed());
}

test "index cursor: with no values, every item is one that is searched for" {
    var fixture: Fixture = undefined;
    try fixture.init(&ordered_nodes, .{});
    defer fixture.deinit();
    var cursor = fixture.indexCursor(2);
    defer cursor.deinit();
    try testing.expect(try cursor.seek(&.{.{}}, &.{}, .first));
    try expectInteger(1, &cursor);
    try testing.expect(!try cursor.seek(&.{.{}}, &.{}, .after));
}

test "index cursor: an item with fewer values than searched for is corrupt" {
    var fixture: Fixture = undefined;
    try fixture.init(&.{.{ .index_items = &.{one(1)} }}, .{});
    defer fixture.deinit();
    var cursor = fixture.indexCursor(2);
    defer cursor.deinit();
    const terms: []const Term = &.{ .{}, .{} };
    try testing.expectError(error.Corrupt, cursor.seek(terms, &.{ .{ .integer = 1 }, .null }, .first));
    try testing.expectError(error.Corrupt, cursor.next());
    try testing.expectEqual(0, fixture.borrowed());
    // If the first value decides, the item is not read any further.
    try testing.expect(try cursor.seek(terms, &.{ .{ .integer = 0 }, .null }, .first));
}

test "index cursor: an item is before a bound if seek moves past it" {
    var fixture: Fixture = undefined;
    try fixture.init(&ordered_nodes, .{});
    defer fixture.deinit();
    var cursor = fixture.indexCursor(2);
    defer cursor.deinit();
    for ([_]bool{ false, true }) |is_descending| for (0..11) |integer| for (std.enums.values(Bound)) |bound| {
        const terms: []const Term = &.{ .{ .is_descending = is_descending }, .{} };
        const wanted: Value = .{ .integer = @intCast(integer) };
        try testing.expect(try cursor.first());
        for (ordered_integers) |candidate| {
            errdefer std.debug.print("{d} and {t} of {d}\n", .{ candidate, bound, integer });
            const is_before = if (is_descending) candidate > integer else candidate < integer;
            try testing.expectEqual(is_before or (candidate == integer and bound == .after), try cursor.isBefore(terms, &.{wanted}, bound));
            // Without values, all items are equal.
            try testing.expectEqual(bound == .after, try cursor.isBefore(terms, &.{}, bound));
            _ = try cursor.next();
        }
    };
}

test "index cursor: turning back and forth between pages is not taken for a loop" {
    var fixture: Fixture = undefined;
    try fixture.init(&ordered_nodes, .{});
    defer fixture.deinit();
    var cursor = fixture.indexCursor(2);
    defer cursor.deinit();
    try testing.expect(try seekInteger(&cursor, 9, .first));
    for (0..100) |_| {
        for ([_]i64{ 7, 5 }) |integer| {
            try testing.expect(try cursor.previous());
            try expectInteger(integer, &cursor);
        }
        for ([_]i64{ 7, 9 }) |integer| {
            try testing.expect(try cursor.next());
            try expectInteger(integer, &cursor);
        }
    }
}

fn countItemsBack(cursor: *IndexCursor) Error!usize {
    var count: usize = 0;
    var found = try cursor.last();
    while (found) : (count += 1) found = try cursor.previous();
    return count;
}

test "index cursor: walking back and searching end with an error in a loop" {
    // A page that points to itself, two pages that point to each other, a tree where only the start
    // goes back to the root, and a tree that points to the same leaf many times.
    for ([_][]const Node{
        &.{.{ .index_branch = .{ .cells = &.{.{ 2, one(1) }}, .right = 2 } }},
        &.{
            .{ .index_branch = .{ .cells = &.{.{ 3, one(1) }}, .right = 3 } },
            .{ .index_branch = .{ .cells = &.{.{ 2, one(1) }}, .right = 2 } },
        },
        &.{
            .{ .index_branch = .{ .cells = &.{.{ 2, one(1) }}, .right = 3 } },
            .{ .index_items = &.{one(1)} },
        },
        &.{
            .{ .index_branch = .{ .cells = &.{ .{ 3, one(1) }, .{ 3, one(1) }, .{ 3, one(1) } }, .right = 3 } },
            .{ .index_items = &.{one(1)} },
        },
    }, 0..) |nodes, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        var fixture: Fixture = undefined;
        try fixture.init(nodes, .{});
        defer fixture.deinit();
        var cursor = fixture.indexCursor(2);
        defer cursor.deinit();
        try testing.expectError(error.Corrupt, countItemsBack(&cursor));
        try testing.expectError(error.Corrupt, cursor.previous());
        try testing.expectEqual(0, fixture.borrowed());
        // A search visits only one leaf, so it does not see the last loop.
        if (i < 3) {
            try testing.expectError(error.Corrupt, seekInteger(&cursor, 1, .first));
            try testing.expectError(error.Corrupt, cursor.next());
            try testing.expectEqual(0, fixture.borrowed());
        } else try testing.expect(try seekInteger(&cursor, 1, .first));
    }
}

test "index cursor: in a tree with a wrong order or broken bytes, a search ends and never stops before the target" {
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    var broken: usize = 0;
    var placed: usize = 0;
    for (0..6_000) |round| {
        errdefer std.debug.print("round {d}\n", .{round});
        var fixture: Fixture = undefined;
        try fixture.init(&ordered_nodes, .{ .capacity = max_depth + 1 });
        defer fixture.deinit();
        for (0..random.intRangeAtMost(usize, 1, 4)) |_| {
            const page = random.intRangeAtMost(u64, 1, ordered_nodes.len);
            // The last byte of each page is the integer of its first item, which changes only the order.
            const at = switch (random.uintLessThan(u8, 3)) {
                0 => random.uintLessThan(u64, 20),
                1 => random.intRangeLessThan(u64, 480, tree_fixture.test_usable_size),
                else => tree_fixture.test_usable_size - 1,
            };
            const value = if (random.boolean()) random.uintAtMost(u8, 12) else random.int(u8);
            try fixture.file.writeAt(&.{value}, page * tree_fixture.test_page_size + at);
        }
        var cursor = fixture.indexCursor(2);
        defer cursor.deinit();
        const wanted: Value = .{ .integer = random.uintAtMost(u8, 10) };
        const bound = random.enumValue(Bound);
        if (cursor.seek(&.{.{}}, &.{wanted}, bound)) |found| {
            if (found) {
                placed += 1;
                const content = try cursor.readContent(testing.allocator);
                defer content.deinit(testing.allocator);
                var reader: @import("record.zig").Reader = try .init(content.bytes);
                const order = orderValues((try reader.next()).?, wanted, .binary);
                try testing.expect(order == .gt or (order == .eq and bound == .first));
            } else try testing.expectEqual(0, fixture.borrowed());
        } else |err| {
            try testing.expectEqual(error.Corrupt, err);
            try testing.expectEqual(0, fixture.borrowed());
            broken += 1;
        }
        if (countItemsBack(&cursor)) |_| {} else |err| try testing.expectEqual(error.Corrupt, err);
        try testing.expectEqual(0, fixture.borrowed());
    }
    try testing.expect(broken > 100 and placed > 1000);
}

test "index cursor: a failed read while searching or walking back is reported until the cursor is placed again" {
    for (1..ordered_nodes.len + 1) |fail_read| {
        errdefer std.debug.print("read {d}\n", .{fail_read});
        var fixture: Fixture = undefined;
        try fixture.init(&ordered_nodes, .{ .fail_read = fail_read });
        defer fixture.deinit();
        var cursor = fixture.indexCursor(2);
        defer cursor.deinit();
        // A search reads only three pages.
        if (fail_read <= 3) {
            try testing.expectError(error.InputOutput, seekInteger(&cursor, 5, .first));
        } else try testing.expectError(error.InputOutput, countItemsBack(&cursor));
        try testing.expectError(error.InputOutput, cursor.previous());
        try testing.expectEqual(0, fixture.borrowed());
        try testing.expect(try seekInteger(&cursor, 5, .first));
        try testing.expectEqual(ordered_integers.len, try countItemsBack(&cursor));
    }
}

test "index cursor: too small a cache is reported while searching and walking back" {
    var fixture: Fixture = undefined;
    try fixture.init(&ordered_nodes, .{ .capacity = 2 });
    defer fixture.deinit();
    var cursor = fixture.indexCursor(2);
    defer cursor.deinit();
    try testing.expectError(error.CacheFull, cursor.last());
    try testing.expectError(error.CacheFull, seekInteger(&cursor, 5, .first));
    try testing.expectEqual(0, fixture.borrowed());
}

test "index cursor: the values that are asked for are read from an item, which has no more and no fewer" {
    // The values are `a`, 7, `bc`, and NULL.
    var fixture: Fixture = undefined;
    try fixture.init(&.{.{ .index_items = &.{"\x05\x0f\x01\x11\x00a\x07bc"} }}, .{});
    defer fixture.deinit();
    var cursor = fixture.indexCursor(2);
    defer cursor.deinit();
    try testing.expect(try cursor.first());
    try testing.expectEqual(9, try cursor.contentLen());
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var values: [2]Value = undefined;
    try cursor.readValues(arena, &.{ 1, null, 0, null }, &values);
    try testing.expectEqualDeep(&[_]Value{ .{ .text = "bc" }, .{ .text = "a" } }, &values);
    try cursor.readValues(arena, &.{ null, 1, null, 0 }, &values);
    try testing.expectEqualDeep(&[_]Value{ .null, .{ .integer = 7 } }, &values);
    for ([_][]const ?usize{ &.{}, &.{ 0, 1, null }, &.{ 0, 1, null, null, null } }) |places| {
        try testing.expectError(error.Corrupt, cursor.readValues(arena, places, &values));
    }
}

test "index cursor: the rowid is the last value of an item, and anything else there is corrupt" {
    // The text `a`, and then a rowid in each form that an integer can have.
    for ([_]struct { Error!i64, []const u8 }{
        .{ 7, "\x03\x0f\x01a\x07" },
        .{ 0, "\x03\x0f\x08a" },
        .{ 1, "\x03\x0f\x09a" },
        .{ -2, "\x03\x0f\x06a\xff\xff\xff\xff\xff\xff\xff\xfe" },
        // NULL, a real number, a text, a long text, no value, and one value too many.
        .{ error.Corrupt, "\x03\x0f\x00a" },
        .{ error.Corrupt, "\x03\x0f\x07a\x3f\xf0\x00\x00\x00\x00\x00\x00" },
        .{ error.Corrupt, "\x03\x0f\x0faa" },
        .{ error.Corrupt, "\x03\x0f\x1faaaaaaaaaa" },
        .{ error.Corrupt, "\x02\x0fa" },
        .{ error.Corrupt, "\x04\x0f\x09\x09a" },
    }, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        var fixture: Fixture = undefined;
        try fixture.init(&.{.{ .index_items = &.{case[1]} }}, .{});
        defer fixture.deinit();
        var cursor = fixture.indexCursor(2);
        defer cursor.deinit();
        try testing.expect(try cursor.seek(&.{.{}}, &.{.{ .text = "a" }}, .first));
        try testing.expect(try cursor.startsWith(&.{ .{}, .{} }, &.{.{ .text = "a" }}));
        try testing.expect(!try cursor.startsWith(&.{.{}}, &.{.{ .text = "b" }}));
        try testing.expectEqual(0, try cursor.overflowPageCount());
        try testing.expectEqual(case[0], cursor.readRowid(1));
    }
}
