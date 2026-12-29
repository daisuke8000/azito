//! The file checker. Accounts for every page and returns what is broken as a kind and a page
//! number.
//!
//! It checks which page is used from where, how the inside of each tree page is filled, whether each
//! tree page may be where it is in its tree, the rowid order of table trees, and the depth of the
//! leaves. It does not check the key order of index
//! trees, whether the rows of an index match those of its table, or the values in the rows. Only
//! the main file is read. A file whose `-journal` or `-wal` still holds content that is needed is
//! refused, as in `Database`. The shared lock is held during the check, and the exclusive lock for
//! a file in WAL mode. A file in WAL mode without write permission may be rewritten during the
//! check, because the shared lock does not prevent that, so problems that do not exist may be
//! returned. In that case `may_race_with_wal` in the given `Report` becomes true.

const std = @import("std");
const Allocator = std.mem.Allocator;
const create_table = @import("create_table.zig");
const Cursor = @import("cursor.zig").Cursor;
const FaultStorage = @import("fault_storage.zig").FaultStorage;
const Header = @import("header.zig").Header;
const header_reader = @import("header.zig");
const mem_storage = @import("mem_storage.zig");
const overflow = @import("overflow.zig");
const Page = @import("pager.zig").Page;
const Pager = @import("pager.zig").Pager;
const pager_module = @import("pager.zig");
const Payload = @import("tree_page.zig").Payload;
const read_start = @import("read_start.zig");
const record = @import("record.zig");
const Storage = @import("storage.zig").Storage;
const text = @import("text.zig");
const tree_fixture = @import("tree_fixture.zig");
const TreePage = @import("tree_page.zig").TreePage;
const tree_page = @import("tree_page.zig");
const tree_path = @import("tree_path.zig");
const TreeKind = @import("tree_path.zig").TreeKind;
const testing = std.testing;

/// The kind of a problem.
pub const Kind = enum {
    /// The header cannot be read. Nothing else was checked. The page is 1.
    header,
    /// The page count in the header is larger than the number of pages in the file. The page is 1.
    /// The rest is checked with a count worked out from the file size.
    page_count,
    /// The file ends in the middle of this page.
    truncated,
    /// A page number on this page, or the first freelist page number in the header (then the page
    /// is 1), points to a page that cannot be used: 0, a number above the page count in the header,
    /// or the lock page.
    bad_reference,
    /// Used from two or more places.
    used_twice,
    /// Not used from anywhere.
    unused,
    /// Part of the page cannot be read as a tree page, so what follows from there cannot be
    /// visited. This is also given when a cell or freeblock does not lie between the start of the
    /// content area and the usable size, and when the page must not be where it is in its tree, so
    /// that reading the tree stops there: a page of the other kind of tree, an empty leaf that is
    /// not a root, an interior page without cells that is not page 1, or a page that is too deep.
    tree_page,
    /// This page of `sqlite_schema` has a row whose root page number cannot be read.
    schema_row,
    /// A chain of overflow pages ends at this page before the length of the content is reached, or
    /// continues after this page although it should end here.
    overflow_length,
    /// A freelist trunk lists more leaves than fit in one page.
    freelist_trunk,
    /// The free page count in the header differs from the total of trunks and leaves. The page is
    /// 1.
    freelist_count,
    /// The kind or parent recorded for this page in the pointer map differs from how the page is
    /// used.
    pointer_map,
    /// Cells or freeblocks overlap inside a tree page.
    block_overlap,
    /// The fragment total in the header of a tree page differs from the number of bytes that belong
    /// to neither a cell nor a freeblock. If any cell or freeblock is unreadable or overlaps, the
    /// bytes cannot be counted, so this is not checked.
    fragment_count,
    /// The fragment total in the header of a tree page is larger than 60.
    fragment_limit,
    /// The freeblocks are not in order of increasing offset. This is also given when the gap to the
    /// next freeblock is less than 4 bytes, because SQLite always merges such freeblocks.
    freeblock_order,
    /// This page of a table tree has a rowid that is not larger than the previous one, or one
    /// outside the range set by the rowids of the pages above.
    rowid_order,
    /// The depth from the children of this interior page to the leaves differs between the
    /// children.
    leaf_depth,
};

/// One problem that was found.
pub const Problem = struct {
    kind: Kind,
    page: u32,

    fn lessThan(_: void, a: Problem, b: Problem) bool {
        if (a.page != b.page) return a.page < b.page;
        return @backingInt(a.kind) < @backingInt(b.kind);
    }
};

/// Damage is not returned as an error but as a `Problem`.
pub const Error = Storage.Error || read_start.RefusedError || error{
    /// Newer than the known formats.
    Unsupported,
};

/// The maximum fragment total of one tree page.
const max_fragmented_len = 60;

/// At most 3 pages are borrowed at once: a tree page, an overflow page, and a pointer map page. The
/// rest of the room is to avoid reading map pages again.
const cache_capacity = 8;

/// Checks `file` and returns every problem found, in order of page number. Each pair of a kind and
/// a page appears only once. The result is empty if there are no problems. A file of size 0 is an
/// empty database and has no problems. Free the result with `gpa`. While another connection is
/// rewriting the file, returns `error.Busy` without waiting.
///
/// `report` is overwritten however the check ends. If `may_race_with_wal` is true, the problems
/// found may come from another connection rewriting the file during the check, not from real
/// damage.
pub fn check(gpa: Allocator, file: Storage, report: *read_start.Report) Error![]const Problem {
    const found = read_start.begin(file, report) catch |err| switch (err) {
        error.NotADatabase, error.Corrupt => return gpa.dupe(Problem, &.{.{ .kind = .header, .page = 1 }}),
        else => |e| return e,
    };
    // Even if the release fails, the result of the check is correct. A remaining lock is dropped
    // when `file` is closed.
    defer file.unlock(.none) catch {};
    const salvaged = found orelse return &.{};
    const header = salvaged.header;

    var pager: Pager = .init(gpa, file, header, cache_capacity);
    defer pager.deinit();
    var checker: Checker = .{
        .gpa = gpa,
        .pager = &pager,
        .header = header,
        .layout = .init(header),
        .used = try .initEmpty(gpa, header.page_count),
    };
    defer checker.deinit();

    if (!salvaged.page_count_fits) try checker.add(.page_count, 1);
    if (try file.size() < @as(u64, header.page_count) * header.page_size) try checker.add(.truncated, header.page_count);
    checker.reservePages();
    // Look at the trees first, so that the trees can still be followed when a page is used by both
    // a tree and the freelist.
    try checker.checkTrees();
    try checker.checkFreelist();
    try checker.checkUnused();

    const problems = try gpa.dupe(Problem, checker.problems.keys());
    std.mem.sort(Problem, problems, {}, Problem.lessThan);
    return problems;
}

/// The pages whose place is fixed by their number.
const Layout = struct {
    /// The lock page. The file may not reach that far.
    lock_page: u32,
    /// The number of pages from one pointer map page to the next. null if there is no pointer map.
    map_stride: ?u32,

    fn init(header: Header) Layout {
        return .{
            .lock_page = pager_module.lock_offset / header.page_size + 1,
            .map_stride = if (header.largest_root_page == 0) null else header.usableSize() / map_entry_len + 1,
        };
    }

    /// The pointer map page that covers page `number`, which is 2 or more. If `number` is itself a
    /// map page, this is `number`.
    fn mapPage(self: Layout, number: u32) ?u32 {
        const stride = self.map_stride orelse return null;
        const page = (number - 2) / stride * stride + 2;
        // A map page that meets the lock page moves to the next page, but the position of the next
        // map page does not change.
        return if (page == self.lock_page) page + 1 else page;
    }
};

/// The number of bytes in one pointer map entry: 1 byte for the kind and 4 bytes for the parent
/// page number.
const map_entry_len = 5;

/// How a page is used. The numbers are the kinds written in the pointer map.
const Use = enum(u8) {
    root = 1,
    free = 2,
    overflow_first = 3,
    overflow_next = 4,
    tree_child = 5,
};

const Checker = struct {
    gpa: Allocator,
    pager: *Pager,
    header: Header,
    layout: Layout,
    /// The pages that have been used. Page 1 is bit 0.
    used: std.bit_set.Dynamic,
    /// The work left for walking the trees. Taken from the end.
    pending: std.ArrayList(Task) = .empty,
    /// The cells and freeblocks of the current tree page. The memory is reused.
    blocks: std.ArrayList(Block) = .empty,
    problems: std.array_hash_map.Auto(Problem, void) = .empty,

    const Task = union(enum) {
        /// Read a tree page that is used for the first time. Each page is added only once.
        read: TreeItem,
        /// Settle the depth of an interior page after all of its children have been read. It is
        /// added before the children, so it is taken only after all of them are done.
        finish: Heights,
    };

    const TreeItem = struct {
        page: u32,
        is_schema: bool,
        /// The kind of the tree. null for a root whose row does not tell it, and then any kind is
        /// fine.
        kind: ?TreeKind,
        /// The number of pages above this one.
        depth: usize = 0,
        /// The index in `pending` of the parent's `finish`. null for a root.
        parent: ?usize = null,
        range: RowidRange = .{},
    };

    /// The range of rowids allowed on a table tree page, as set by the rowids of the pages above.
    const RowidRange = struct {
        /// Rowids are larger than this. null means no limit.
        above: ?i64 = null,
        /// Rowids are at most this.
        max: i64 = std.math.maxInt(i64),

        fn contains(self: RowidRange, rowid: i64) bool {
            if (self.above) |above| if (rowid <= above) return false;
            return rowid <= self.max;
        }
    };

    /// The number of levels from the children of one interior page to the leaves.
    const Heights = struct {
        page: u32,
        parent: ?usize,
        /// The number of levels of the first child whose depth became known. A leaf is 1.
        child: ?u32 = null,
        differs: bool = false,
    };

    const Block = struct {
        offset: usize,
        len: usize,

        fn lessThan(_: void, a: Block, b: Block) bool {
            return a.offset < b.offset;
        }
    };

    fn deinit(self: *Checker) void {
        self.used.deinit(self.gpa);
        self.pending.deinit(self.gpa);
        self.blocks.deinit(self.gpa);
        self.problems.deinit(self.gpa);
    }

    fn add(self: *Checker, kind: Kind, page: u32) Allocator.Error!void {
        try self.problems.put(self.gpa, .{ .kind = kind, .page = page }, {});
    }

    /// The lock page and the pointer map pages are in use without anything pointing to them.
    fn reservePages(self: *Checker) void {
        const page_count = self.header.page_count;
        if (self.layout.lock_page <= page_count) self.used.set(self.layout.lock_page - 1);
        const stride = self.layout.map_stride orelse return;
        // Keeps the addition from overflowing near the maximum page number.
        var number: u64 = 2;
        while (number <= page_count) : (number += stride) {
            const page = self.layout.mapPage(@intCast(number)).?;
            if (page <= page_count) self.used.set(page - 1);
        }
    }

    /// Uses page `number`, which was found on page `holder`, in the way `how`. Returns true if the
    /// page may be used and this is its first use. If false, do not follow it any further.
    fn use(self: *Checker, number: u32, how: Use, holder: u32) Error!bool {
        if (number == 0 or number > self.header.page_count or number == self.layout.lock_page) {
            try self.add(.bad_reference, holder);
            return false;
        }
        try self.checkMapEntry(number, how, switch (how) {
            .root, .free => 0,
            .overflow_first, .overflow_next, .tree_child => holder,
        });
        if (self.used.isSet(number - 1)) {
            try self.add(.used_twice, number);
            return false;
        }
        self.used.set(number - 1);
        return true;
    }

    fn checkMapEntry(self: *Checker, number: u32, how: Use, parent: u32) Error!void {
        if (number == 1) return;
        const map_page = self.layout.mapPage(number) orelse return;
        if (map_page == number) return;
        const page = try self.borrow(map_page) orelse return;
        defer self.pager.release(page);
        const entry = page.bytes[(number - map_page - 1) * map_entry_len ..][0..map_entry_len];
        if (entry[0] != @backingInt(how) or readU32(entry[1..]) != parent) try self.add(.pointer_map, number);
    }

    /// Borrows a page whose number was checked with `use`. If the page is cut short, adds a problem
    /// and returns null.
    fn borrow(self: *Checker, number: u32) Error!?Page {
        return self.pager.borrow(number) catch |err| switch (err) {
            error.Corrupt => {
                try self.add(.truncated, number);
                return null;
            },
            error.CacheFull => unreachable, // Fewer pages than `cache_capacity` are borrowed.
            else => |e| return e,
        };
    }

    /// Walks the `sqlite_schema` tree and every tree whose root is listed there.
    fn checkTrees(self: *Checker) Error!void {
        self.used.set(0);
        try self.pending.append(self.gpa, .{ .read = .{ .page = 1, .is_schema = true, .kind = .table } });
        // A broken tree can be arbitrarily deep, so do not use recursion.
        while (self.pending.pop()) |task| switch (task) {
            .read => |item| try self.checkTreePage(item),
            .finish => |heights| if (heights.differs) {
                // There is no telling which depth is right, so do not compare with the page above.
                try self.add(.leaf_depth, heights.page);
            } else if (heights.child) |child| self.noteHeight(heights.parent, child + 1),
        };
    }

    /// One of the children of `parent` has `height` levels down to its leaves.
    fn noteHeight(self: *Checker, parent: ?usize, height: u32) void {
        const heights = &self.pending.items[parent orelse return].finish;
        const expected = heights.child orelse {
            heights.child = height;
            return;
        };
        if (height != expected) heights.differs = true;
    }

    fn checkTreePage(self: *Checker, item: TreeItem) Error!void {
        const page = try self.borrow(item.page) orelse return;
        defer self.pager.release(page);
        const tree = TreePage.init(page, self.header.usableSize()) catch return self.add(.tree_page, item.page);
        try self.checkSpace(tree, item.page);
        const own_kind: TreeKind = .of(tree.kind);
        const place: tree_path.Place = .{ .page = item.page, .kind = item.kind orelse own_kind, .depth = item.depth };
        if (!place.isAllowed() or !place.accepts(tree)) try self.add(.tree_page, item.page);
        const is_ordered = areRowidsOrdered(tree, item.range);
        if (!is_ordered) try self.add(.rowid_order, item.page);

        // Follow the children even of a page that must not be here, so that they do not become
        // unused. They are compared with the kind of this page, because one problem would otherwise
        // spread to all of them.
        var child: TreeItem = .{
            .page = undefined,
            .is_schema = item.is_schema,
            .kind = own_kind,
            .depth = item.depth + 1,
            .parent = self.pending.items.len,
            .range = item.range,
        };
        if (tree.kind.isLeaf()) {
            self.noteHeight(item.parent, 1);
        } else {
            try self.pending.append(self.gpa, .{ .finish = .{ .page = item.page, .parent = item.parent } });
        }
        for (0..tree.cell_count) |i| {
            const cell = tree.cell(i) catch {
                try self.add(.tree_page, item.page);
                continue;
            };
            switch (cell) {
                .table_interior => |interior| {
                    child.page = interior.left_child;
                    // Do not narrow the children's range with the rowids of a page whose order is
                    // wrong, because one problem would then spread to sound children.
                    if (is_ordered) child.range.max = interior.rowid;
                    try self.useChild(child, item.page);
                    if (is_ordered) child.range = .{ .above = interior.rowid, .max = item.range.max };
                },
                .index_interior => |interior| {
                    child.page = interior.left_child;
                    try self.useChild(child, item.page);
                    _ = try self.useOverflow(interior.payload, item.page);
                },
                .index_leaf => |leaf| _ = try self.useOverflow(leaf.payload, item.page),
                .table_leaf => |leaf| {
                    const is_whole = try self.useOverflow(leaf.payload, item.page);
                    if (item.is_schema) try self.useRoot(leaf.payload, is_whole, item.page);
                },
            }
        }
        if (tree.right_child) |number| {
            child.page = number;
            try self.useChild(child, item.page);
        }
    }

    fn useChild(self: *Checker, child: TreeItem, holder: u32) Error!void {
        if (!try self.use(child.page, .tree_child, holder)) return;
        try self.pending.append(self.gpa, .{ .read = child });
    }

    /// Checks that cells, freeblocks, and fragments exactly fill the space from the start of the
    /// content area to the usable size without overlapping. Unreadable cells are not added as
    /// problems here.
    fn checkSpace(self: *Checker, tree: TreePage, number: u32) Error!void {
        if (tree.fragmented_len > max_fragmented_len) try self.add(.fragment_limit, number);

        self.blocks.clearRetainingCapacity();
        var is_whole = true;
        for (0..tree.cell_count) |i| {
            const placed = tree.placedCell(i) catch {
                is_whole = false;
                continue;
            };
            try self.blocks.append(self.gpa, .{ .offset = placed.offset, .len = placed.len });
        }
        if (!try self.collectFreeblocks(tree, number)) is_whole = false;
        std.mem.sort(Block, self.blocks.items, {}, Block.lessThan);

        var end = tree.content_offset;
        var gap_len: usize = 0;
        for (self.blocks.items) |block| {
            if (block.offset < end) return self.add(.block_overlap, number);
            gap_len += block.offset - end;
            end = block.offset + block.len;
        }
        gap_len += tree.bytes.len - end;
        if (is_whole and gap_len != tree.fragmented_len) try self.add(.fragment_count, number);
    }

    /// Adds the freeblocks to `blocks` and checks their order. Returns true if the list could be
    /// read to its end.
    fn collectFreeblocks(self: *Checker, tree: TreePage, number: u32) Error!bool {
        var offset: usize = tree.first_freeblock;
        while (offset != 0) {
            const found = tree.freeblockAt(offset) catch {
                try self.add(.tree_page, number);
                return false;
            };
            try self.blocks.append(self.gpa, .{ .offset = offset, .len = found.block.len });
            const next = found.next_offset;
            if (next != 0) {
                const end = offset + found.block.len;
                if (next <= offset) {
                    // A list that goes back may be a loop, so do not follow it.
                    try self.add(.freeblock_order, number);
                    return false;
                }
                // Anything before `end` is an overlap, which `checkSpace` finds.
                if (next >= end and next < end + tree_page.min_block_len) try self.add(.freeblock_order, number);
            }
            offset = next;
        }
        return true;
    }

    /// Uses the chain of overflow pages of a cell on page `holder`. Returns true if every page in
    /// it is used for the first time and the length matches.
    fn useOverflow(self: *Checker, payload: Payload, holder: u32) Error!bool {
        var number = payload.overflow_page orelse return true;
        const spilled_len = payload.len - @as(u32, @intCast(payload.local.len));
        const chunk_len = self.header.usableSize() - overflow.link_len;
        var remaining = std.math.divCeil(u32, spilled_len, chunk_len) catch unreachable; // Never divides by 0.
        var how: Use = .overflow_first;
        var previous = holder;
        // Even if the chain is a loop, this ends at the first page used a second time.
        while (try self.use(number, how, previous)) {
            const page = try self.borrow(number) orelse return false;
            const next = readU32(page.bytes);
            self.pager.release(page);
            remaining -= 1;
            if ((next == 0) != (remaining == 0)) {
                try self.add(.overflow_length, number);
                return false;
            }
            if (remaining == 0) return true;
            how = .overflow_next;
            previous = number;
            number = next;
        }
        return false;
    }

    /// Uses the root page listed in one row of `sqlite_schema`. `is_whole` tells whether the whole
    /// content can be read.
    ///
    /// The statement is parsed only when its root page is used for the first time. In a broken file
    /// many cells can point to the same long content, but this keeps the total length parsed below
    /// the size of the file: each parsed row has a root page of its own, which is longer than the
    /// part of the row on the tree page, and overflow pages of its own for the rest.
    fn useRoot(self: *Checker, payload: Payload, is_whole: bool, holder: u32) Error!void {
        const content = self.readRow(payload, is_whole) catch |err| switch (err) {
            error.Corrupt => return self.add(.schema_row, holder),
            error.CacheFull => unreachable, // Fewer pages than `cache_capacity` are borrowed.
            else => |e| return e,
        };
        defer content.deinit(self.gpa);
        const root = readRoot(content.bytes) catch |err| switch (err) {
            error.Corrupt => return self.add(.schema_row, holder),
        } orelse return;
        const number = std.math.cast(u32, root) orelse return self.add(.bad_reference, holder);
        if (!try self.use(number, .root, holder)) return;
        // The statement that tells the kind may be cut short.
        const kind = if (is_whole) try readRootKind(self.gpa, content.bytes, self.header.text_encoding orelse .utf8) else null;
        try self.pending.append(self.gpa, .{ .read = .{ .page = number, .is_schema = false, .kind = kind } });
    }

    /// The content of a row of `sqlite_schema`, or only the part on the tree page if not `is_whole`.
    /// The root page number is near the start of the row, so that part is usually enough for it.
    fn readRow(self: *Checker, payload: Payload, is_whole: bool) overflow.Error!overflow.Content {
        if (!is_whole) return .{ .bytes = payload.local, .allocated = null };
        const reader: overflow.PayloadReader = try .init(self.pager, self.header.usableSize(), payload);
        return reader.readAll(self.gpa);
    }

    fn checkFreelist(self: *Checker) Error!void {
        // The page is an array of 4-byte numbers, of which the first two are the next trunk and the
        // number of leaves.
        const max_leaves = self.header.usableSize() / 4 - 2;
        var total: u64 = 0;
        var is_total_known = true;
        var holder: u32 = 1;
        var trunk = self.header.first_freelist_page;
        while (trunk != 0) {
            // If the freelist cannot be read to its end, the total is unknown.
            if (!try self.use(trunk, .free, holder)) return;
            const page = try self.borrow(trunk) orelse return;
            defer self.pager.release(page);
            const leaf_count = readU32(page.bytes[4..]);
            if (leaf_count > max_leaves) {
                try self.add(.freelist_trunk, trunk);
                is_total_known = false;
            } else {
                for (0..leaf_count) |i| _ = try self.use(readU32(page.bytes[8 + i * 4 ..]), .free, trunk);
                total += 1 + leaf_count;
            }
            holder = trunk;
            trunk = readU32(page.bytes);
        }
        if (is_total_known and total != self.header.freelist_count) try self.add(.freelist_count, 1);
    }

    fn checkUnused(self: *Checker) Error!void {
        for (0..self.header.page_count) |i| {
            if (!self.used.isSet(i)) try self.add(.unused, @intCast(i + 1));
        }
    }
};

/// Whether the rowids of a table tree page increase without repeating and lie inside `range`. Index
/// tree pages and unreadable cells are not checked.
fn areRowidsOrdered(tree: TreePage, range: Checker.RowidRange) bool {
    var rest = range;
    for (0..tree.cell_count) |i| {
        const rowid = switch (tree.cell(i) catch continue) {
            inline .table_interior, .table_leaf => |cell| cell.rowid,
            .index_interior, .index_leaf => return true,
        };
        if (!rest.contains(rowid)) return false;
        rest.above = rowid;
    }
    return true;
}

/// Reads the root page number, the 4th column, from a row of `sqlite_schema`. null for things that
/// have no root. `payload` may be cut short as long as it includes the 4th column.
fn readRoot(payload: []const u8) record.Error!?i64 {
    var reader: record.Reader = try .init(payload);
    for (0..3) |_| _ = try reader.next() orelse return error.Corrupt;
    return switch (try reader.next() orelse return error.Corrupt) {
        .integer => |root| if (root == 0) null else root,
        .null => null,
        .real, .text, .blob => error.Corrupt,
    };
}

/// Reads from a whole row of `sqlite_schema` which kind of tree its root starts. null if the row does
/// not tell, as when the statement cannot be read. Such a table cannot be opened either.
fn readRootKind(gpa: Allocator, payload: []const u8, encoding: header_reader.TextEncoding) Allocator.Error!?TreeKind {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reader = record.Reader.init(payload) catch return null;
    const object = try readText(arena, &reader, encoding) orelse return null;
    if (std.mem.eql(u8, object, "index")) return .index;
    if (!std.mem.eql(u8, object, "table")) return null;
    // The name, the table name, and the root page.
    for (0..3) |_| _ = reader.next() catch return null;
    const sql = try readText(arena, &reader, encoding) orelse return null;
    const definition = try create_table.parse(arena, sql) orelse return null;
    return if (definition.without_rowid) .index else .table;
}

/// Returns the next value as UTF-8. null if it is not text or cannot be read.
fn readText(arena: Allocator, reader: *record.Reader, encoding: header_reader.TextEncoding) Allocator.Error!?[]const u8 {
    const value = reader.next() catch return null;
    return switch (value orelse return null) {
        .text => |bytes| try text.toUtf8(arena, bytes, encoding),
        .null, .integer, .real, .blob => null,
    };
}

fn readU32(bytes: []const u8) u32 {
    return std.mem.readInt(u32, bytes[0..4], .big);
}

const test_page_size = tree_fixture.test_page_size;
const test_page_count = 10;
const Bytes = [test_page_count * test_page_size]u8;

/// Rows of `sqlite_schema`. The root page number is a 1-byte integer at the end. The statement is
/// NULL.
const table_row = "\x06\x17\x11\x11\x01\x00tablet1t1\x03";
const index_row = "\x06\x17\x11\x11\x01\x00indexi1t1\x04";

/// An auto_vacuum file without problems. The usable size is 500. Page 1 is `sqlite_schema`, and 2
/// is the pointer map. 3 is the root of a table, with 5 and 6 as its children. 4 is the root of an
/// index, which overflows to 7 and 8. 9 is a freelist trunk, and 10 is its leaf.
fn soundBytes() Bytes {
    var bytes: Bytes = @splat(0);
    const head = bytes[0..header_reader.len];
    @memcpy(head[0..24], "SQLite format 3\x00\x02\x00\x01\x01\x0c\x40\x20\x20");
    setU32(&bytes, 1, 28, test_page_count);
    setU32(&bytes, 1, 32, 9);
    setU32(&bytes, 1, 36, 2);
    setU32(&bytes, 1, 44, 4);
    setU32(&bytes, 1, 52, 4);
    setU32(&bytes, 1, 56, 1);

    tree_fixture.writeNode(pageOf(&bytes, 1), header_reader.len, .{ .rows = &.{ table_row, index_row } });
    for ([_]struct { u8, u32 }{ .{ 1, 0 }, .{ 1, 0 }, .{ 5, 3 }, .{ 5, 3 }, .{ 3, 4 }, .{ 4, 7 }, .{ 2, 0 }, .{ 2, 0 } }, 0..) |entry, i| {
        pageOf(&bytes, 2)[i * 5] = entry[0];
        setU32(&bytes, 2, i * 5 + 1, entry[1]);
    }
    tree_fixture.writeNode(pageOf(&bytes, 3), 0, .{ .interior = .{ .cells = &.{.{ 5, 1 }}, .right = 6 } });
    tree_fixture.writeNode(pageOf(&bytes, 5), 0, .{ .leaf = &.{1} });
    tree_fixture.writeNode(pageOf(&bytes, 6), 0, .{ .leaf = &.{2} });

    // A payload of length 1030. 38 bytes stay on the page, and exactly 2 overflow pages are filled.
    const cell = "\x88\x06" ++ @as([38]u8, @splat('x')) ++ "\x00\x00\x00\x07";
    const offset = tree_fixture.test_usable_size - cell.len;
    @memcpy(pageOf(&bytes, 4)[0..10], "\x0a\x00\x00\x00\x01" ++ [_]u8{ offset >> 8, offset & 0xff, 0, offset >> 8, offset & 0xff });
    @memcpy(pageOf(&bytes, 4)[offset..][0..cell.len], cell);
    setU32(&bytes, 7, 0, 8);

    setU32(&bytes, 9, 4, 1);
    setU32(&bytes, 9, 8, 10);
    return bytes;
}

fn pageOf(bytes: *Bytes, number: u32) *[test_page_size]u8 {
    return bytes[(number - 1) * test_page_size ..][0..test_page_size];
}

fn setU32(bytes: *Bytes, number: u32, offset: usize, value: u32) void {
    std.mem.writeInt(u32, pageOf(bytes, number)[offset..][0..4], value, .big);
}

/// Checks a file with the content `bytes` from a `Storage` in memory. Pass `fault` to inject a
/// failure.
fn checkBytes(gpa: Allocator, bytes: []const u8, fault: ?*FaultStorage) ![]const Problem {
    var clock: mem_storage.ManualClock = .{};
    var prng: std.Random.DefaultPrng = .init(0);
    var mem: mem_storage.MemStorage = .init(testing.allocator, clock.clock(), prng.random());
    defer mem.deinit();
    const inner = try mem.open();
    var file = inner;
    if (fault) |f| {
        errdefer inner.close();
        file = try f.wrap(inner);
    }
    defer file.close();
    try inner.writeAt(bytes, 0);
    var report: read_start.Report = .{};
    return check(gpa, file, &report);
}

fn expectProblems(expected: []const Problem, bytes: []const u8) !void {
    const problems = try checkBytes(testing.allocator, bytes, null);
    defer testing.allocator.free(problems);
    try testing.expectEqualSlices(Problem, expected, problems);
}

test "check: a sound file and an empty file have no problems" {
    try expectProblems(&.{}, &soundBytes());
    try expectProblems(&.{}, "");
}

test "check: one broken place gives its own kinds and pages" {
    const Case = struct { page: u32, offset: usize, bytes: []const u8, expected: []const Problem };
    for ([_]Case{
        // In the header: the page count, the start of the freelist, and the free page count.
        .{ .page = 1, .offset = 31, .bytes = "\x0b", .expected = &.{.{ .kind = .page_count, .page = 1 }} },
        .{ .page = 1, .offset = 28, .bytes = "\xff\xff\xff\xff", .expected = &.{.{ .kind = .page_count, .page = 1 }} },
        .{ .page = 1, .offset = 31, .bytes = "\x09", .expected = &.{.{ .kind = .bad_reference, .page = 9 }} },
        .{ .page = 1, .offset = 35, .bytes = "\x0b", .expected = &.{
            .{ .kind = .bad_reference, .page = 1 }, .{ .kind = .unused, .page = 9 }, .{ .kind = .unused, .page = 10 },
        } },
        .{ .page = 1, .offset = 39, .bytes = "\x03", .expected = &.{.{ .kind = .freelist_count, .page = 1 }} },
        .{ .page = 1, .offset = 36, .bytes = "\x01", .expected = &.{.{ .kind = .freelist_count, .page = 1 }} },
        // The root in the index row. 0 is the same as having none. The last row is placed first on
        // the page.
        .{ .page = 1, .offset = schema_root_offset, .bytes = "\x00", .expected = &.{
            .{ .kind = .unused, .page = 4 }, .{ .kind = .unused, .page = 7 }, .{ .kind = .unused, .page = 8 },
        } },
        .{ .page = 1, .offset = schema_root_offset, .bytes = "\xff", .expected = &.{
            .{ .kind = .bad_reference, .page = 1 }, .{ .kind = .unused, .page = 4 },
            .{ .kind = .unused, .page = 7 },        .{ .kind = .unused, .page = 8 },
        } },
        // An unused serial type.
        .{ .page = 1, .offset = schema_root_offset - index_row.len + 5, .bytes = "\x0a", .expected = &.{
            .{ .kind = .schema_row, .page = 1 }, .{ .kind = .unused, .page = 4 },
            .{ .kind = .unused, .page = 7 },     .{ .kind = .unused, .page = 8 },
        } },
        // The kinds and parents in the pointer map.
        .{ .page = 2, .offset = 0, .bytes = "\x05", .expected = &.{.{ .kind = .pointer_map, .page = 3 }} },
        .{ .page = 2, .offset = 10, .bytes = "\x00", .expected = &.{.{ .kind = .pointer_map, .page = 5 }} },
        .{ .page = 2, .offset = 14, .bytes = "\x04", .expected = &.{.{ .kind = .pointer_map, .page = 5 }} },
        .{ .page = 2, .offset = 20, .bytes = "\x04", .expected = &.{.{ .kind = .pointer_map, .page = 7 }} },
        .{ .page = 2, .offset = 26, .bytes = "\x01", .expected = &.{.{ .kind = .pointer_map, .page = 8 }} },
        .{ .page = 2, .offset = 34, .bytes = "\x01", .expected = &.{.{ .kind = .pointer_map, .page = 9 }} },
        .{ .page = 2, .offset = 35, .bytes = "\x01", .expected = &.{.{ .kind = .pointer_map, .page = 10 }} },
        // The kind, the cell pointers, and the right child of a tree page.
        .{ .page = 3, .offset = 0, .bytes = "\x00", .expected = &.{
            .{ .kind = .tree_page, .page = 3 }, .{ .kind = .unused, .page = 5 }, .{ .kind = .unused, .page = 6 },
        } },
        .{ .page = 3, .offset = 12, .bytes = "\xff", .expected = &.{ .{ .kind = .tree_page, .page = 3 }, .{ .kind = .unused, .page = 5 } } },
        .{ .page = 3, .offset = 11, .bytes = "\x00", .expected = &.{ .{ .kind = .bad_reference, .page = 3 }, .{ .kind = .unused, .page = 6 } } },
        .{ .page = 3, .offset = 11, .bytes = "\x05", .expected = &.{ .{ .kind = .used_twice, .page = 5 }, .{ .kind = .unused, .page = 6 } } },
        .{ .page = 3, .offset = 11, .bytes = "\x03", .expected = &.{
            .{ .kind = .used_twice, .page = 3 }, .{ .kind = .pointer_map, .page = 3 }, .{ .kind = .unused, .page = 6 },
        } },
        .{ .page = 3, .offset = 11, .bytes = "\x02", .expected = &.{ .{ .kind = .used_twice, .page = 2 }, .{ .kind = .unused, .page = 6 } } },
        .{ .page = 3, .offset = 11, .bytes = "\x01", .expected = &.{ .{ .kind = .used_twice, .page = 1 }, .{ .kind = .unused, .page = 6 } } },
        // The next page number of an overflow page.
        .{ .page = 7, .offset = 3, .bytes = "\x00", .expected = &.{ .{ .kind = .overflow_length, .page = 7 }, .{ .kind = .unused, .page = 8 } } },
        .{ .page = 7, .offset = 0, .bytes = "\xff", .expected = &.{ .{ .kind = .bad_reference, .page = 7 }, .{ .kind = .unused, .page = 8 } } },
        .{ .page = 7, .offset = 3, .bytes = "\x07", .expected = &.{
            .{ .kind = .used_twice, .page = 7 }, .{ .kind = .pointer_map, .page = 7 }, .{ .kind = .unused, .page = 8 },
        } },
        .{ .page = 8, .offset = 3, .bytes = "\x05", .expected = &.{.{ .kind = .overflow_length, .page = 8 }} },
        // In the freelist: the next trunk, the number of leaves, and a leaf.
        .{ .page = 9, .offset = 3, .bytes = "\x09", .expected = &.{.{ .kind = .used_twice, .page = 9 }} },
        .{ .page = 9, .offset = 3, .bytes = "\x0b", .expected = &.{.{ .kind = .bad_reference, .page = 9 }} },
        .{ .page = 9, .offset = 7, .bytes = "\x7c", .expected = &.{ .{ .kind = .freelist_trunk, .page = 9 }, .{ .kind = .unused, .page = 10 } } },
        .{ .page = 9, .offset = 7, .bytes = "\x00", .expected = &.{ .{ .kind = .freelist_count, .page = 1 }, .{ .kind = .unused, .page = 10 } } },
        .{ .page = 9, .offset = 11, .bytes = "\x08", .expected = &.{
            .{ .kind = .used_twice, .page = 8 }, .{ .kind = .pointer_map, .page = 8 }, .{ .kind = .unused, .page = 10 },
        } },
        .{ .page = 9, .offset = 11, .bytes = "\x00", .expected = &.{ .{ .kind = .bad_reference, .page = 9 }, .{ .kind = .unused, .page = 10 } } },
    }) |case| {
        errdefer std.debug.print("page {d}, offset {d}, bytes {x}\n", .{ case.page, case.offset, case.bytes });
        var bytes = soundBytes();
        @memcpy(pageOf(&bytes, case.page)[case.offset..][0..case.bytes.len], case.bytes);
        try expectProblems(case.expected, &bytes);
    }
}

/// The offset in page 1 of the root page number in `index_row`. Cells are placed from the end of
/// the page, and before this one comes the cell of the table row: 2 bytes for the length and rowid,
/// and then the row.
const schema_root_offset = tree_fixture.test_usable_size - (2 + table_row.len) - 1;

test "check: a page that nobody uses at the end of the file is found" {
    var bytes = soundBytes();
    setU32(&bytes, 1, 28, test_page_count + 1);
    try expectProblems(&.{.{ .kind = .unused, .page = 11 }}, &(bytes ++ @as([test_page_size]u8, @splat(0))));
}

test "check: pages after the recorded page count are not looked at" {
    try expectProblems(&.{}, &(soundBytes() ++ @as([test_page_size]u8, @splat(0xff))));
}

test "check: several broken places are all found" {
    var bytes = soundBytes();
    setU32(&bytes, 1, 28, 200);
    setU32(&bytes, 1, 36, 200);
    pageOf(&bytes, 2)[0] = 0;
    pageOf(&bytes, 6)[0] = 0;
    setU32(&bytes, 8, 0, 8);
    setU32(&bytes, 9, 8, 7);
    try expectProblems(&.{
        .{ .kind = .page_count, .page = 1 },
        .{ .kind = .freelist_count, .page = 1 },
        .{ .kind = .pointer_map, .page = 3 },
        .{ .kind = .tree_page, .page = 6 },
        .{ .kind = .used_twice, .page = 7 },
        .{ .kind = .pointer_map, .page = 7 },
        .{ .kind = .overflow_length, .page = 8 },
        .{ .kind = .unused, .page = 10 },
    }, &bytes);
}

test "check: a file cut short is found where it ends" {
    const bytes = soundBytes();
    // The freelist leaf at the end. Its content is never read.
    try expectProblems(&.{ .{ .kind = .page_count, .page = 1 }, .{ .kind = .bad_reference, .page = 9 } }, bytes[0 .. 9 * test_page_size]);
    try expectProblems(&.{.{ .kind = .truncated, .page = 10 }}, bytes[0 .. bytes.len - 1]);
    // The freelist trunk.
    try expectProblems(&.{ .{ .kind = .page_count, .page = 1 }, .{ .kind = .truncated, .page = 9 } }, bytes[0 .. 8 * test_page_size + 1]);
    // Only the header is left.
    try expectProblems(&.{
        .{ .kind = .page_count, .page = 1 },
        .{ .kind = .truncated, .page = 1 },
        .{ .kind = .bad_reference, .page = 1 },
    }, bytes[0..header_reader.len]);
}

test "check: a header that cannot be read is one problem, and a newer format is refused" {
    var bytes = soundBytes();
    try expectProblems(&.{.{ .kind = .header, .page = 1 }}, bytes[0 .. header_reader.len - 1]);
    bytes[0] = 's';
    try expectProblems(&.{.{ .kind = .header, .page = 1 }}, &bytes);
    bytes = soundBytes();
    bytes[21] = 65;
    try expectProblems(&.{.{ .kind = .header, .page = 1 }}, &bytes);
    bytes = soundBytes();
    bytes[19] = 3;
    try testing.expectError(error.Unsupported, checkBytes(testing.allocator, &bytes, null));
}

test "check: randomly broken files end with problems on real pages" {
    const sound = soundBytes();
    var prng: std.Random.DefaultPrng = .init(0);
    const random = prng.random();
    var broken: usize = 0;
    for (0..20_000) |round| {
        errdefer std.debug.print("round {d}\n", .{round});
        var bytes = sound;
        for (0..random.intRangeAtMost(usize, 1, 4)) |_| {
            // Pick from the area near the page header or from the whole page, so that the changes
            // are likely to hit a page number.
            const limit: usize = if (random.boolean()) 48 else test_page_size;
            pageOf(&bytes, random.intRangeAtMost(u32, 1, test_page_count))[random.uintLessThan(usize, limit)] =
                if (random.boolean()) random.uintAtMost(u8, test_page_count + 1) else random.int(u8);
        }
        const len = if (random.uintLessThan(u8, 8) == 0) random.uintAtMost(usize, bytes.len) else bytes.len;
        const problems = checkBytes(testing.allocator, bytes[0..len], null) catch |err| {
            try testing.expectEqual(error.Unsupported, err);
            continue;
        };
        defer testing.allocator.free(problems);
        for (problems, 0..) |problem, i| {
            // Even if the page size changes, the page count cannot exceed the one for the smallest
            // size.
            try testing.expect(problem.page >= 1 and problem.page <= test_page_count);
            if (i > 0) try testing.expect(Problem.lessThan({}, problems[i - 1], problem));
        }
        if (problems.len > 0) broken += 1;
    }
    try testing.expect(broken > 5000);
}

test "check: failed reads and running out of memory are reported" {
    const bytes = soundBytes();
    const faults = try FaultStorage.runUntilSuccess(testing.allocator, .{ .op = .read }, &bytes, struct {
        fn run(sound: *const Bytes, fault: *FaultStorage) !void {
            const problems = try checkBytes(testing.allocator, sound, fault);
            defer testing.allocator.free(problems);
            try testing.expectEqual(0, problems.len);
        }
    }.run);
    // The header, and every page except the freelist leaf.
    try testing.expect(faults >= test_page_count);

    var broken = bytes;
    setU32(&broken, 3, 8, 0);
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator, file_bytes: *const Bytes) !void {
            gpa.free(try checkBytes(gpa, file_bytes, null));
        }
    }.run, .{&broken});
}

/// A file with a single table whose root is page 2. `nodes` are the pages from 2 on. The usable
/// size is 500, and there is no pointer map. Free the result with `testing.allocator`.
fn tableBytes(nodes: []const tree_fixture.Node) ![]u8 {
    return treeBytes(table_row[0 .. table_row.len - 1] ++ "\x02", nodes);
}

/// The same as `tableBytes`, but with `row` as the only row of `sqlite_schema`.
fn treeBytes(row: []const u8, nodes: []const tree_fixture.Node) ![]u8 {
    const bytes = try testing.allocator.alloc(u8, (nodes.len + 1) * test_page_size);
    @memset(bytes, 0);
    @memcpy(bytes[0..24], "SQLite format 3\x00\x02\x00\x01\x01\x0c\x40\x20\x20");
    std.mem.writeInt(u32, bytes[28..32], @intCast(nodes.len + 1), .big);
    std.mem.writeInt(u32, bytes[44..48], 4, .big);
    std.mem.writeInt(u32, bytes[56..60], 1, .big);
    tree_fixture.writeNode(bytes[0..test_page_size], header_reader.len, .{ .rows = &.{row} });
    for (nodes, 1..) |node, i| tree_fixture.writeNode(bytes[i * test_page_size ..][0..test_page_size], 0, node);
    return bytes;
}

const Edit = struct { usize, []const u8 };

/// A file with one table leaf that has freeblocks and fragments. It has no problems. 6-byte cells
/// start at 452, 458, 470, 482, and 494. The freeblocks are 4 bytes from 464 and 6 bytes from each
/// of 476 and 488. The 2 bytes from 468 are a fragment.
fn spaceBytes() ![]u8 {
    const bytes = try tableBytes(&.{.{ .leaf = &.{ 1, 2, 3, 4, 5, 6, 7, 8 } }});
    applyEdits(bytes, &.{
        .{ 1, "\x01\xd0\x00\x05\x01\xc4\x02" },
        .{ 8, "\x01\xee\x01\xe2\x01\xd6\x01\xca\x01\xc4\x00\x00\x00\x00\x00\x00" },
        .{ 464, "\x01\xdc\x00\x04\x00\x00" },
        .{ 476, "\x01\xe8\x00\x06\x00\x00" },
        .{ 488, "\x00\x00\x00\x06\x00\x00" },
    });
    return bytes;
}

/// Changes page 2.
fn applyEdits(bytes: []u8, edits: []const Edit) void {
    for (edits) |edit| @memcpy(bytes[test_page_size + edit[0] ..][0..edit[1].len], edit[1]);
}

test "check: one broken place in the space of a tree page gives its own kind" {
    const Case = struct { edits: []const Edit, expected: ?Kind };
    for ([_]Case{
        .{ .edits = &.{}, .expected = null },
        // A cell or freeblock starts before the content area or goes past the usable size.
        .{ .edits = &.{.{ 8, "\x01\xc3" }}, .expected = .tree_page },
        .{ .edits = &.{.{ 494, "\x05" }}, .expected = .tree_page },
        .{ .edits = &.{.{ 1, "\x01\xc3" }}, .expected = .tree_page },
        .{ .edits = &.{.{ 490, "\x00\x0d" }}, .expected = .tree_page },
        .{ .edits = &.{.{ 490, "\x00\x03" }}, .expected = .tree_page },
        // A cell with a cell, a freeblock with a cell, and a freeblock with a freeblock.
        .{ .edits = &.{.{ 452, "\x05" }}, .expected = .block_overlap },
        .{ .edits = &.{.{ 466, "\x00\x07" }}, .expected = .block_overlap },
        .{ .edits = &.{ .{ 5, "\x01\xb8" }, .{ 1, "\x01\xb8" }, .{ 440, "\x01\xbc\x00\x08\x01\xd0\x00\x08" } }, .expected = .block_overlap },
        // The fragments differ from the recorded total.
        .{ .edits = &.{.{ 7, "\x01" }}, .expected = .fragment_count },
        .{ .edits = &.{.{ 7, "\x03" }}, .expected = .fragment_count },
        .{ .edits = &.{.{ 5, "\x01\xc3" }}, .expected = .fragment_count },
        .{ .edits = &.{.{ 490, "\x00\x05" }}, .expected = .fragment_count },
        .{ .edits = &.{.{ 494, "\x03" }}, .expected = .fragment_count },
        // Lower the start of the content area to make the fragment total 60 and 61.
        .{ .edits = &.{.{ 5, "\x01\x8a\x3c" }}, .expected = null },
        .{ .edits = &.{.{ 5, "\x01\x89\x3d" }}, .expected = .fragment_limit },
        // A list that goes back to itself, one that goes back to an earlier freeblock, and one with
        // a gap of 3 bytes. A gap of 4 bytes is fine.
        .{ .edits = &.{.{ 488, "\x01\xe8" }}, .expected = .freeblock_order },
        .{ .edits = &.{.{ 488, "\x01\xd0" }}, .expected = .freeblock_order },
        .{ .edits = &.{ .{ 5, "\x01\xb9\x05" }, .{ 1, "\x01\xb9" }, .{ 441, "\x01\xc0\x00\x04\x00\x00\x00\x01\xd0\x00\x04" } }, .expected = .freeblock_order },
        .{ .edits = &.{ .{ 5, "\x01\xb8\x06" }, .{ 1, "\x01\xb8" }, .{ 440, "\x01\xc0\x00\x04\x00\x00\x00\x00\x01\xd0\x00\x04" } }, .expected = null },
    }, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        const bytes = try spaceBytes();
        defer testing.allocator.free(bytes);
        applyEdits(bytes, case.edits);
        if (case.expected) |kind| {
            try expectProblems(&.{.{ .kind = kind, .page = 2 }}, bytes);
        } else try expectProblems(&.{}, bytes);
    }
}

test "check: rowids out of order or out of the range of the pages above are found" {
    const min = std.math.minInt(i64);
    const max = std.math.maxInt(i64);
    // 2 is the root, and its children are 3 and 4. The children of 3 are 5 and 6, and those of 4
    // are 7, 8, and 9.
    const sound = [_]tree_fixture.Node{
        .{ .interior = .{ .cells = &.{.{ 3, 20 }}, .right = 4 } },
        .{ .interior = .{ .cells = &.{.{ 5, 10 }}, .right = 6 } },
        .{ .interior = .{ .cells = &.{ .{ 7, 30 }, .{ 8, 40 } }, .right = 9 } },
        .{ .leaf = &.{ min, 10 } },
        .{ .leaf = &.{ 11, 20 } },
        .{ .leaf = &.{ 21, 30 } },
        .{ .leaf = &.{ 31, 39 } },
        .{ .leaf = &.{ 41, max } },
    };
    const Case = struct { page: u32, node: tree_fixture.Node, wrong: []const u32 };
    for ([_]Case{
        .{ .page = 5, .node = sound[3], .wrong = &.{} },
        // Inside a leaf.
        .{ .page = 6, .node = .{ .leaf = &.{ 20, 11 } }, .wrong = &.{6} },
        .{ .page = 6, .node = .{ .leaf = &.{ 11, 11 } }, .wrong = &.{6} },
        // Both ends of the ranges set by the page just above and by the root.
        .{ .page = 5, .node = .{ .leaf = &.{ 1, 11 } }, .wrong = &.{5} },
        .{ .page = 6, .node = .{ .leaf = &.{ 10, 20 } }, .wrong = &.{6} },
        .{ .page = 6, .node = .{ .leaf = &.{ 11, 21 } }, .wrong = &.{6} },
        .{ .page = 7, .node = .{ .leaf = &.{ 20, 30 } }, .wrong = &.{7} },
        // The rowid of an interior page is smaller than one in its left child, or equal to the
        // first one in the next child.
        .{ .page = 3, .node = .{ .interior = .{ .cells = &.{.{ 5, 9 }}, .right = 6 } }, .wrong = &.{5} },
        .{ .page = 3, .node = .{ .interior = .{ .cells = &.{.{ 5, 11 }}, .right = 6 } }, .wrong = &.{6} },
        .{ .page = 2, .node = .{ .interior = .{ .cells = &.{.{ 3, 19 }}, .right = 4 } }, .wrong = &.{6} },
        .{ .page = 2, .node = .{ .interior = .{ .cells = &.{.{ 3, 21 }}, .right = 4 } }, .wrong = &.{7} },
        // The order inside an interior page. It does not spread to the children.
        .{ .page = 4, .node = .{ .interior = .{ .cells = &.{ .{ 7, 30 }, .{ 8, 30 } }, .right = 9 } }, .wrong = &.{4} },
        .{ .page = 4, .node = .{ .interior = .{ .cells = &.{ .{ 7, 40 }, .{ 8, 30 } }, .right = 9 } }, .wrong = &.{4} },
        // The rowid of an interior page is outside the range set by the root.
        .{ .page = 3, .node = .{ .interior = .{ .cells = &.{.{ 5, 25 }}, .right = 6 } }, .wrong = &.{3} },
    }, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        var nodes = sound;
        nodes[case.page - 2] = case.node;
        const bytes = try tableBytes(&nodes);
        defer testing.allocator.free(bytes);
        var expected: [1]Problem = undefined;
        for (case.wrong, expected[0..case.wrong.len]) |page, *problem| problem.* = .{ .kind = .rowid_order, .page = page };
        try expectProblems(expected[0..case.wrong.len], bytes);
    }
}

test "check: the order of index keys is not looked at" {
    const bytes = try tableBytes(&.{
        .{ .index_branch = .{ .cells = &.{.{ 3, "\x02\x01\x01" }}, .right = 4 } },
        .{ .index_items = &.{ "\x02\x01\x09", "\x02\x01\x08" } },
        .{ .index_items = &.{"\x02\x01\x00"} },
    });
    defer testing.allocator.free(bytes);
    try expectProblems(&.{}, bytes);
}

test "check: leaves at different depths are found where the depths meet" {
    const Node = tree_fixture.Node;
    const Case = struct { nodes: []const Node, wrong: ?u32 };
    for ([_]Case{
        .{ .nodes = &.{
            .{ .interior = .{ .cells = &.{.{ 3, 5 }}, .right = 4 } },
            .{ .interior = .{ .cells = &.{.{ 5, 2 }}, .right = 6 } },
            .{ .interior = .{ .cells = &.{.{ 7, 7 }}, .right = 8 } },
            .{ .leaf = &.{1} },
            .{ .leaf = &.{3} },
            .{ .leaf = &.{6} },
            .{ .leaf = &.{8} },
        }, .wrong = null },
        // A root whose left side is shallower, and one whose right side is.
        .{ .nodes = &.{
            .{ .interior = .{ .cells = &.{.{ 3, 5 }}, .right = 4 } },
            .{ .leaf = &.{1} },
            .{ .interior = .{ .cells = &.{.{ 5, 7 }}, .right = 6 } },
            .{ .leaf = &.{6} },
            .{ .leaf = &.{8} },
        }, .wrong = 2 },
        .{ .nodes = &.{
            .{ .interior = .{ .cells = &.{.{ 3, 5 }}, .right = 4 } },
            .{ .interior = .{ .cells = &.{.{ 5, 2 }}, .right = 6 } },
            .{ .leaf = &.{8} },
            .{ .leaf = &.{1} },
            .{ .leaf = &.{3} },
        }, .wrong = 2 },
        // Only the part under 4, a child of the root, differs. It does not spread to the root.
        .{ .nodes = &.{
            .{ .interior = .{ .cells = &.{.{ 3, 5 }}, .right = 4 } },
            .{ .interior = .{ .cells = &.{.{ 5, 2 }}, .right = 6 } },
            .{ .interior = .{ .cells = &.{.{ 7, 9 }}, .right = 8 } },
            .{ .leaf = &.{1} },
            .{ .leaf = &.{3} },
            .{ .leaf = &.{6} },
            .{ .interior = .{ .cells = &.{.{ 9, 12 }}, .right = 10 } },
            .{ .leaf = &.{10} },
            .{ .leaf = &.{13} },
        }, .wrong = 4 },
        // An index tree.
        .{ .nodes = &.{
            .{ .index_branch = .{ .cells = &.{.{ 3, "\x02\x01\x01" }}, .right = 4 } },
            .{ .index_items = &.{"\x02\x01\x00"} },
            .{ .index_branch = .{ .cells = &.{.{ 5, "\x02\x01\x03" }}, .right = 6 } },
            .{ .index_items = &.{"\x02\x01\x02"} },
            .{ .index_items = &.{"\x02\x01\x04"} },
        }, .wrong = 2 },
    }, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        const bytes = try tableBytes(case.nodes);
        defer testing.allocator.free(bytes);
        if (case.wrong) |page| {
            try expectProblems(&.{.{ .kind = .leaf_depth, .page = page }}, bytes);
        } else try expectProblems(&.{}, bytes);
    }
}

/// Whether walking the table whose root is page 2 of `nodes` is refused.
fn isWalkRefused(nodes: []const tree_fixture.Node) !bool {
    var fixture: tree_fixture.Fixture = undefined;
    try fixture.init(nodes, .{});
    defer fixture.deinit();
    var cursor = fixture.cursor(2);
    defer cursor.deinit();
    var found = cursor.first();
    while (found) |is_row| : (found = cursor.next()) {
        if (!is_row) return false;
    } else |err| {
        try testing.expectEqual(error.Corrupt, err);
        return true;
    }
}

test "check: a page that must not be where it is in its tree is found, as when the table is read" {
    const Node = tree_fixture.Node;
    const root: Node = .{ .interior = .{ .cells = &.{ .{ 3, 10 }, .{ 4, 20 } }, .right = 5 } };
    const first: Node = .{ .leaf = &.{1} };
    const middle: Node = .{ .leaf = &.{11} };
    const last: Node = .{ .leaf = &.{21} };
    const empty: Node = .{ .leaf = &.{} };
    const Case = struct { nodes: []const Node, expected: []const Problem };
    for ([_]Case{
        .{ .nodes = &.{ root, first, middle, last }, .expected = &.{} },
        // Only a root may be an empty leaf.
        .{ .nodes = &.{empty}, .expected = &.{} },
        .{ .nodes = &.{ root, empty, middle, last }, .expected = &.{.{ .kind = .tree_page, .page = 3 }} },
        .{ .nodes = &.{ root, first, empty, last }, .expected = &.{.{ .kind = .tree_page, .page = 4 }} },
        .{ .nodes = &.{ root, first, middle, empty }, .expected = &.{.{ .kind = .tree_page, .page = 5 }} },
        // A leaf and a subtree of an index. The pages of the subtree are sound among themselves.
        .{ .nodes = &.{ root, first, .{ .index_items = &.{"\x02\x01\x01"} }, last }, .expected = &.{.{ .kind = .tree_page, .page = 4 }} },
        .{ .nodes = &.{
            .{ .interior = .{ .cells = &.{.{ 3, 10 }}, .right = 4 } },
            .{ .interior = .{ .cells = &.{.{ 5, 5 }}, .right = 6 } },
            .{ .index_branch = .{ .cells = &.{.{ 7, "\x02\x01\x02" }}, .right = 8 } },
            .{ .leaf = &.{1} },
            .{ .leaf = &.{6} },
            .{ .index_items = &.{"\x02\x01\x01"} },
            .{ .index_items = &.{"\x02\x01\x03"} },
        }, .expected = &.{.{ .kind = .tree_page, .page = 4 }} },
        // An interior page without cells, as the root and below it.
        .{ .nodes = &.{ .{ .no_cells = 3 }, first }, .expected = &.{.{ .kind = .tree_page, .page = 2 }} },
        .{ .nodes = &.{
            .{ .interior = .{ .cells = &.{.{ 3, 10 }}, .right = 4 } },
            .{ .interior = .{ .cells = &.{.{ 5, 5 }}, .right = 6 } },
            .{ .no_cells = 7 },
            .{ .leaf = &.{1} },
            .{ .leaf = &.{6} },
            .{ .leaf = &.{11} },
        }, .expected = &.{.{ .kind = .tree_page, .page = 4 }} },
    }, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        const bytes = try tableBytes(case.nodes);
        defer testing.allocator.free(bytes);
        try expectProblems(case.expected, bytes);
        try testing.expectEqual(case.expected.len > 0, try isWalkRefused(case.nodes));
    }
}

test "check: the first page may be an interior page with nothing but a right child" {
    const row = table_row[0 .. table_row.len - 1] ++ "\x02";
    const bytes = try tableBytes(&.{ .{ .leaf = &.{1} }, .{ .rows = &.{row} } });
    defer testing.allocator.free(bytes);
    tree_fixture.writeNode(bytes[0..test_page_size], header_reader.len, .{ .no_cells = 3 });
    try expectProblems(&.{}, bytes);
}

test "check: a tree 20 pages deep has no problems, and only the first page below that is found" {
    // Every interior page has a leaf on its left, so the depths of the leaves differ too, except at
    // the bottom.
    for ([_]u32{ tree_path.max_depth, tree_path.max_depth + 1, tree_path.max_depth + 3 }) |depth| {
        errdefer std.debug.print("depth {d}\n", .{depth});
        var nodes: [2 * (tree_path.max_depth + 3)]tree_fixture.Node = undefined;
        var cells: [tree_path.max_depth + 3][1]tree_fixture.Node.Child = undefined;
        var rowids: [tree_path.max_depth + 3][1]i64 = undefined;
        // Pages 2 to `depth` are interior pages, the next is the leaf at the bottom, and after it
        // come the leaves on the left.
        for (0..depth - 1) |i| {
            const left: u32 = @intCast(2 + depth + i);
            rowids[i] = .{@intCast(i)};
            cells[i] = .{.{ left, @intCast(i) }};
            nodes[i] = .{ .interior = .{ .cells = &cells[i], .right = @intCast(3 + i) } };
            nodes[left - 2] = .{ .leaf = &rowids[i] };
        }
        nodes[depth - 1] = .{ .leaf = &.{1000} };
        const used = nodes[0 .. 2 * depth - 1];
        const bytes = try tableBytes(used);
        defer testing.allocator.free(bytes);
        const problems = try checkBytes(testing.allocator, bytes, null);
        defer testing.allocator.free(problems);
        var too_deep: std.ArrayList(u32) = .empty;
        defer too_deep.deinit(testing.allocator);
        for (problems) |problem| switch (problem.kind) {
            .tree_page => try too_deep.append(testing.allocator, problem.page),
            else => try testing.expectEqual(.leaf_depth, problem.kind),
        };
        const refused = try isWalkRefused(used);
        try testing.expectEqual(depth > tree_path.max_depth, refused);
        // The children of the last page that is not too deep.
        const expected: []const u32 = switch (depth) {
            tree_path.max_depth => &.{},
            else => &.{ tree_path.max_depth + 2, 2 + depth + tree_path.max_depth - 1 },
        };
        try testing.expectEqualSlices(u32, expected, too_deep.items);
    }
}

/// A row of `sqlite_schema` whose root is page 2, with the names left out.
fn rootRow(comptime object: []const u8, comptime sql: []const u8) []const u8 {
    return comptime &[_]u8{ 7, 13 + 2 * object.len, 0, 0, 1, (13 + 2 * sql.len) >> 7 | 0x80, (13 + 2 * sql.len) & 0x7f } ++ object ++ "\x02" ++ sql;
}

/// `ascii` in UTF-16le.
fn wide(comptime ascii: []const u8) []const u8 {
    comptime var bytes: []const u8 = "";
    inline for (ascii) |byte| bytes = bytes ++ &[_]u8{ byte, 0 };
    return bytes;
}

test "check: a root of the other kind than its schema row says is found" {
    const table_sql = "CREATE TABLE t(a)";
    const keyed_sql = "CREATE TABLE t(a PRIMARY KEY) WITHOUT ROWID";
    const table_node: tree_fixture.Node = .{ .leaf = &.{1} };
    const index_node: tree_fixture.Node = .{ .index_items = &.{"\x02\x01\x01"} };
    const Case = struct { row: []const u8, is_wide: bool = false, table: bool, index: bool };
    for ([_]Case{
        .{ .row = rootRow("table", table_sql), .table = true, .index = false },
        .{ .row = rootRow("table", keyed_sql), .table = false, .index = true },
        .{ .row = rootRow("index", "CREATE INDEX i ON t(a)"), .table = false, .index = true },
        .{ .row = rootRow(wide("table"), wide(table_sql)), .is_wide = true, .table = true, .index = false },
        // The statement cannot be read, so the kind is not known.
        .{ .row = rootRow("table", "CREATE TABLE t(a\""), .table = true, .index = true },
    }, 0..) |case, i| {
        for ([_]tree_fixture.Node{ table_node, index_node }, [_]bool{ case.table, case.index }) |node, is_sound| {
            errdefer std.debug.print("case {d}, {t}\n", .{ i, node });
            const bytes = try treeBytes(case.row, &.{node});
            defer testing.allocator.free(bytes);
            if (case.is_wide) bytes[59] = 2;
            try expectProblems(if (is_sound) &.{} else &.{.{ .kind = .tree_page, .page = 2 }}, bytes);
        }
    }

    // Reading the statement allocates memory.
    const bytes = try treeBytes(rootRow("table", keyed_sql), &.{table_node});
    defer testing.allocator.free(bytes);
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator, file_bytes: []const u8) !void {
            gpa.free(try checkBytes(gpa, file_bytes, null));
        }
    }.run, .{bytes});
}

test "check: a payload length that needs one more page is found at the last overflow page" {
    var bytes = soundBytes();
    // Change 1030 to 1526, which keeps the same length on the page.
    const cell_offset = std.mem.readInt(u16, pageOf(&bytes, 4)[8..10], .big);
    @memcpy(pageOf(&bytes, 4)[cell_offset..][0..2], "\x8b\x76");
    try expectProblems(&.{.{ .kind = .overflow_length, .page = 8 }}, &bytes);
}

test "check: a page with randomly broken space ends with problems" {
    const sound = try spaceBytes();
    defer testing.allocator.free(sound);
    const bytes = try testing.allocator.dupe(u8, sound);
    defer testing.allocator.free(bytes);
    var prng: std.Random.DefaultPrng = .init(0);
    const random = prng.random();
    var seen: std.EnumSet(Kind) = .empty;
    for (0..20_000) |round| {
        errdefer std.debug.print("round {d}\n", .{round});
        @memcpy(bytes, sound);
        for (0..random.intRangeAtMost(usize, 1, 4)) |_| {
            // In the header and the cell pointers, or where the cells and freeblocks are.
            const offset = if (random.boolean()) random.uintLessThan(usize, 18) else random.intRangeLessThan(usize, 440, test_page_size);
            bytes[test_page_size + offset] = random.int(u8);
        }
        const problems = try checkBytes(testing.allocator, bytes, null);
        defer testing.allocator.free(problems);
        for (problems) |problem| seen.insert(problem.kind);
    }
    for ([_]Kind{ .tree_page, .block_overlap, .fragment_count, .fragment_limit, .freeblock_order, .rowid_order }) |kind| {
        errdefer std.debug.print("{t}\n", .{kind});
        try testing.expect(seen.contains(kind));
    }
}

/// A large file with many holes. Pages that were not written read as 0.
const SparseFile = struct {
    page_count: u32,
    pages: std.array_hash_map.Auto(u32, *[page_size]u8) = .empty,
    arena: std.heap.ArenaAllocator,

    const page_size = 1024;
    /// The lock page.
    const lock_page = 1048577;

    /// A file where everything except page 1 and the pointer map is free. If `skip_lock` is false,
    /// the lock page is put in the freelist too.
    fn init(self: *SparseFile, page_count: u32, has_map: bool, skip_lock: bool) !void {
        self.* = .{ .page_count = page_count, .arena = .init(testing.allocator) };
        errdefer self.arena.deinit();
        const head = try self.page(1);
        @memcpy(head[0..24], "SQLite format 3\x00\x04\x00\x01\x01\x00\x40\x20\x20");
        std.mem.writeInt(u32, head[28..32], page_count, .big);
        std.mem.writeInt(u32, head[52..56], @intFromBool(has_map), .big);
        @memcpy(head[100..108], "\x0d\x00\x00\x00\x00\x04\x00\x00");

        var next_map: u32 = 2;
        var trunk: *[page_size]u8 = head;
        var trunk_link: usize = 32;
        var leaf_count: u32 = max_leaves;
        var free_count: u32 = 0;
        for (2..page_count + 1) |i| {
            const number: u32 = @intCast(i);
            if (has_map and number == next_map) {
                // One map page for every 1024 / 5 = 204 entries. The 5116th map page falls exactly
                // on the lock page, so it becomes the page after it.
                const map = try self.page(if (number == lock_page) number + 1 else number);
                for (0..204) |entry| map[entry * 5] = 2;
                next_map += 205;
                if (number != lock_page) continue;
            }
            if (number == lock_page and skip_lock) continue;
            if (has_map and number == lock_page + 1) continue;
            free_count += 1;
            if (leaf_count == max_leaves) {
                std.mem.writeInt(u32, trunk[trunk_link..][0..4], number, .big);
                trunk = try self.page(number);
                trunk_link = 0;
                leaf_count = 0;
                continue;
            }
            std.mem.writeInt(u32, trunk[8 + leaf_count * 4 ..][0..4], number, .big);
            leaf_count += 1;
            std.mem.writeInt(u32, trunk[4..8], leaf_count, .big);
        }
        std.mem.writeInt(u32, head[36..40], free_count, .big);
    }

    const max_leaves = page_size / 4 - 2;

    fn page(self: *SparseFile, number: u32) !*[page_size]u8 {
        const bytes = try self.arena.allocator().create([page_size]u8);
        bytes.* = @splat(0);
        try self.pages.putNoClobber(self.arena.allocator(), number, bytes);
        return bytes;
    }

    fn storage(self: *SparseFile) Storage {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: Storage.VTable = vtable: {
        var functions: Storage.VTable = undefined;
        functions.readAt = readAt;
        functions.size = size;
        functions.lock = lock;
        functions.unlock = lock;
        functions.openSibling = openSibling;
        break :vtable functions;
    };

    fn openSibling(_: *anyopaque, _: []const u8, _: Storage.OpenOptions) Storage.Error!Storage {
        return error.FileNotFound;
    }

    fn lock(_: *anyopaque, _: Storage.LockLevel) Storage.Error!void {}

    fn size(ptr: *anyopaque) Storage.Error!u64 {
        const self: *SparseFile = @ptrCast(@alignCast(ptr));
        return @as(u64, self.page_count) * page_size;
    }

    /// Reads the header or a single page.
    fn readAt(ptr: *anyopaque, buffer: []u8, offset: u64) Storage.Error!usize {
        const self: *SparseFile = @ptrCast(@alignCast(ptr));
        std.debug.assert(offset % page_size == 0 and buffer.len <= page_size);
        if (self.pages.get(@intCast(offset / page_size + 1))) |bytes| {
            @memcpy(buffer, bytes[0..buffer.len]);
        } else @memset(buffer, 0);
        return buffer.len;
    }

    fn expect(self: *SparseFile, expected: []const Problem) !void {
        var report: read_start.Report = .{};
        const problems = try check(testing.allocator, self.storage(), &report);
        defer testing.allocator.free(problems);
        try testing.expectEqualSlices(Problem, expected, problems);
    }
};

test "check: the lock page is not used, and a map page that meets it moves to the next page" {
    // Includes the first two pointer map pages after the lock page.
    const page_count = SparseFile.lock_page + 250;
    const Case = struct { has_map: bool, skip_lock: bool };
    for ([_]Case{
        .{ .has_map = true, .skip_lock = true },
        .{ .has_map = false, .skip_lock = true },
        .{ .has_map = false, .skip_lock = false },
    }) |case| {
        errdefer std.debug.print("{any}\n", .{case});
        var file: SparseFile = undefined;
        try file.init(page_count, case.has_map, case.skip_lock);
        defer file.arena.deinit();
        if (case.skip_lock) {
            try file.expect(&.{});
            continue;
        }
        // The trunk that points to the lock page. From page 2 on, the free pages come in groups of
        // one trunk and 254 leaves.
        const trunk = 2 + (SparseFile.lock_page - 2) / 255 * 255;
        try file.expect(&.{.{ .kind = .bad_reference, .page = trunk }});
    }
}

/// A handle that lets the test choose what happens when the exclusive lock is requested. Only one
/// can be used at a time.
const Locked = struct {
    var inner: *const Storage.VTable = undefined;
    var answer: Storage.Error!void = undefined;
    /// Whether to make it look as if another connection rewrote the header when the lock is
    /// requested.
    var breaks_header: bool = undefined;

    fn lock(ptr: *anyopaque, level: Storage.LockLevel) Storage.Error!void {
        if (level == .exclusive) {
            if (breaks_header) try inner.writeAt(ptr, "\x00", 0);
            try answer;
        }
        return inner.lock(ptr, level);
    }
};

test "check: the report tells when a WAL file was checked without the exclusive lock" {
    const Case = struct { version: u8, broken: enum { nothing, page, header }, expected: []const Problem };
    for ([_]Case{
        .{ .version = 1, .broken = .nothing, .expected = &.{} },
        .{ .version = 1, .broken = .page, .expected = &.{.{ .kind = .freelist_count, .page = 1 }} },
        .{ .version = 2, .broken = .nothing, .expected = &.{} },
        .{ .version = 2, .broken = .page, .expected = &.{.{ .kind = .freelist_count, .page = 1 }} },
        .{ .version = 2, .broken = .header, .expected = &.{.{ .kind = .header, .page = 1 }} },
    }) |case| {
        for ([_]Storage.Error!void{ {}, error.AccessDenied }) |answer| {
            errdefer std.debug.print("version {d}, broken {t}, lock {any}\n", .{ case.version, case.broken, answer });
            var clock: mem_storage.ManualClock = .{};
            var prng: std.Random.DefaultPrng = .init(0);
            var mem: mem_storage.MemStorage = .init(testing.allocator, clock.clock(), prng.random());
            defer mem.deinit();
            var file = try mem.open();
            defer file.close();
            var bytes = soundBytes();
            bytes[18..20].* = @splat(case.version);
            if (case.broken == .page) bytes[39] = 3;
            try file.writeAt(&bytes, 0);
            Locked.inner = file.vtable;
            Locked.answer = answer;
            Locked.breaks_header = case.broken == .header;
            var vtable = file.vtable.*;
            vtable.lock = Locked.lock;
            file.vtable = &vtable;

            const is_refused = if (answer) |_| false else |_| true;
            // A flag left over from an earlier check is overwritten.
            var report: read_start.Report = .{ .may_race_with_wal = !is_refused };
            const problems = try check(testing.allocator, file, &report);
            defer testing.allocator.free(problems);
            try testing.expectEqualSlices(Problem, case.expected, problems);
            try testing.expectEqual(case.version == 2 and is_refused, report.may_race_with_wal);
        }
    }
}
