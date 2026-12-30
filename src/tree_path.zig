//! The path from the root of a tree to the current page. Used for walking both table trees and
//! index trees.
//!
//! The user of this decides the order of the walk. The code here keeps the pages on the path
//! borrowed and stops at a broken tree.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Cell = @import("tree_page.zig").Cell;
const overflow = @import("overflow.zig");
const Page = @import("pager.zig").Page;
const Pager = @import("pager.zig").Pager;
const PagerError = @import("pager.zig").Error;
const tree_page = @import("tree_page.zig");
const TreePage = @import("tree_page.zig").TreePage;

/// The maximum number of pages from the root to a leaf.
pub const max_depth = 20;

/// A broken tree gives `error.Corrupt`.
pub const Error = PagerError;

/// The kind of a tree.
pub const TreeKind = enum {
    table,
    index,

    /// The kind of the trees that pages of the kind `page_kind` belong to.
    pub fn of(page_kind: tree_page.Kind) TreeKind {
        return switch (page_kind) {
            .table_interior, .table_leaf => .table,
            .index_interior, .index_leaf => .index,
        };
    }
};

/// Where a page is in a tree. The rules on which page may be where are only here, so that walking
/// a tree and checking a file refuse the same pages.
pub const Place = struct {
    /// The number of the page.
    page: u32,
    kind: TreeKind,
    /// The number of pages above this one. 0 for the root.
    depth: usize,

    /// Whether the page may be here, as far as can be told without reading it. Of the pages that
    /// are too deep, only the first one on a path is refused, because a walk goes no further.
    pub fn isAllowed(self: Place) bool {
        if (self.depth == max_depth) return false;
        // Page 1 is always the root of the `sqlite_schema` table.
        return self.page != 1 or (self.depth == 0 and self.kind == .table);
    }

    /// Whether the page may be here with the content `tree`.
    pub fn accepts(self: Place, tree: TreePage) bool {
        if (TreeKind.of(tree.kind) != self.kind) return false;
        if (tree.cell_count > 0) return true;
        // Only the root of an empty tree is an empty leaf.
        if (tree.kind.isLeaf()) return self.depth == 0;
        // Page 1 has less room, because of the file header. When the only remaining leaf does not
        // fit there, SQLite makes page 1 an interior page that has only a right child.
        return self.page == 1;
    }
};

/// A new path points to no item. Only the pages on the path are kept borrowed, and nothing is
/// borrowed while it points to no item.
pub const Path = struct {
    pager: *Pager,
    /// The value of `Header.usableSize`.
    usable_size: u32,
    /// The number of the root page.
    root: u32,
    kind: TreeKind,
    state: State = .none,
    /// From the root to the current page. Only the first `depth` entries are meaningful.
    levels: [max_depth]Level = undefined,
    depth: usize = 0,
    /// The number of leaves read in a row in the same direction. In a sound tree, each leaf is
    /// visited only once.
    leaves_read: u32 = 0,
    /// The total payload length of the items passed in a row in the same direction. Items whose
    /// length cannot fit in the file are not counted. In a sound tree each byte belongs to only one
    /// item, so this never exceeds the file size.
    content_len: u64 = 0,

    /// What the path points to.
    pub const State = union(enum) {
        none,
        /// The current item. It points into the page of the bottom level.
        item: Cell,
        /// A move failed. The same error is returned until the path is placed again, so that this
        /// is not mistaken for reaching the end.
        failed: Error,
    };

    /// One level of the path.
    pub const Level = struct {
        page: Page,
        tree: TreePage,
        /// The current cell. On an interior page, `cell_count` means the right child.
        index: usize,

        /// The number of the child at `index` of an interior page.
        pub fn child(self: *const Level) Error!u32 {
            if (self.index == self.tree.cell_count) return self.tree.right_child.?;
            return switch (try self.tree.cell(self.index)) {
                inline .table_interior, .index_interior => |cell| cell.left_child,
                .table_leaf, .index_leaf => unreachable, // Leaves have no children.
            };
        }
    };

    /// Empties the path and restarts the count of leaves. Call it before starting again from the
    /// root.
    pub fn restart(self: *Path) void {
        self.reset(.none);
        self.leaves_read = 0;
        self.content_len = 0;
    }

    /// Call this before moving in the other direction. The counts restart from the current leaf.
    pub fn turn(self: *Path) void {
        self.leaves_read = 1;
        self.content_len = 0;
    }

    /// Returns all borrowed pages and sets `state`.
    pub fn reset(self: *Path, state: State) void {
        while (self.depth > 0) self.pop();
        self.state = state;
    }

    /// Records the result of a move in `state`. Returns all the pages if the path no longer points
    /// to an item.
    pub fn settle(self: *Path, moved: Error!?Cell) Error!bool {
        const cell = moved catch |err| {
            self.reset(.{ .failed = err });
            return err;
        };
        if (cell) |found| {
            self.state = .{ .item = found };
            if (self.payloadReader()) |reader| self.content_len += reader.payload.len else |_| {} // A bad length is reported when the content is read.
            return true;
        }
        self.reset(.none);
        return false;
    }

    /// Whether the path points to an item. After a failed move, returns the error of that move.
    pub fn isPlaced(self: *const Path) Error!bool {
        return switch (self.state) {
            .none => false,
            .item => true,
            .failed => |err| err,
        };
    }

    /// The whole content of the current item. Can be called only while the path points to an item.
    /// Call `Content.deinit` when done with it. Content that fits in one page is not copied but
    /// points into the tree page, so it is valid only until the next move.
    pub fn readContent(self: *const Path, gpa: Allocator) Error!overflow.Content {
        return (try self.contentReader()).readAll(gpa);
    }

    /// A reader for parts of the content of the current item. Can be called only while the path
    /// points to an item. The reader is valid only until the next move.
    pub fn contentReader(self: *const Path) Error!overflow.PayloadReader {
        const reader = try self.payloadReader();
        // In a tree where many items point to the same long content, this keeps the amount read
        // from growing to the number of items times the file size.
        if (self.content_len > @as(u64, self.pager.page_count) * self.pager.page_size) return error.Corrupt;
        return reader;
    }

    /// A reader for the content of the current item. Gives `error.Corrupt` if the length cannot fit
    /// in the file.
    fn payloadReader(self: *const Path) error{Corrupt}!overflow.PayloadReader {
        const payload = switch (self.state.item) {
            .table_interior => unreachable, // It has no payload, so the path never stops here.
            inline else => |cell| cell.payload,
        };
        return .init(self.pager, self.usable_size, payload);
    }

    /// Borrows a page and adds it as the bottom level. Gives `error.Corrupt` if the page must not
    /// be in this tree.
    pub fn push(self: *Path, page_number: u32) Error!void {
        const place: Place = .{ .page = page_number, .kind = self.kind, .depth = self.depth };
        if (!place.isAllowed()) return error.Corrupt;
        const page = try self.pager.borrow(page_number);
        errdefer self.pager.release(page);
        const tree: TreePage = try .init(page, self.usable_size);
        if (!place.accepts(tree)) return error.Corrupt;
        if (tree.kind.isLeaf()) {
            // A loop that visits leaves again and again cannot be found by its depth.
            if (self.leaves_read == self.pager.page_count) return error.Corrupt;
            self.leaves_read += 1;
        }
        self.levels[self.depth] = .{ .page = page, .tree = tree, .index = 0 };
        self.depth += 1;
    }

    /// Removes the bottom level and returns its page.
    pub fn pop(self: *Path) void {
        self.depth -= 1;
        self.pager.release(self.levels[self.depth].page);
    }

    /// The bottom level.
    pub fn top(self: *Path) *Level {
        return &self.levels[self.depth - 1];
    }

    /// The current cell of the bottom level.
    pub fn readCell(self: *Path) Error!Cell {
        const level = self.top();
        return level.tree.cell(level.index);
    }
};
