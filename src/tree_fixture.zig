//! A small file made of tree pages. Used only from the tests of `check.zig`, `cursor.zig`,
//! `index_cursor.zig`, and `schema.zig`.

const std = @import("std");
const Cursor = @import("cursor.zig").Cursor;
const FaultStorage = @import("fault_storage.zig").FaultStorage;
const Header = @import("header.zig").Header;
const IndexCursor = @import("index_cursor.zig").IndexCursor;
const max_depth = @import("tree_path.zig").max_depth;
const mem_storage = @import("mem_storage.zig");
const number = @import("number.zig");
const Pager = @import("pager.zig").Pager;
const Storage = @import("storage.zig").Storage;
const testing = std.testing;

/// The page size.
pub const test_page_size = 512;
/// The page size minus the 12 reserved bytes.
pub const test_usable_size = 500;

/// A tree page for the tests. Nodes are numbered as pages from 2, in the order they are listed.
pub const Node = union(enum) {
    /// A table leaf. The content of its rows is `testContent`.
    leaf: []const i64,
    interior: struct { cells: []const Child, right: u32 },
    /// An index leaf without cells.
    index_leaf,
    /// An interior page of an index without cells.
    index_interior,
    /// An interior page of a table without cells.
    no_cells: u32,
    /// An index leaf, given as the content of its items.
    index_items: []const []const u8,
    /// An interior page of an index, given as left children and the content of the items.
    index_branch: struct { cells: []const Item, right: u32 },
    /// A table leaf, given as the content of the rows from rowid 1 on.
    rows: []const []const u8,

    /// The number of the left child, and the largest rowid in it.
    pub const Child = struct { u32, i64 };
    /// The number of the left child, and the content of the item.
    pub const Item = struct { u32, []const u8 };
};

fn writeTestVarint(writer: *std.Io.Writer, rowid: i64) void {
    var buffer: [number.max_varint_len]u8 = undefined;
    writer.writeAll(number.writeVarint(&buffer, @bitCast(rowid))) catch unreachable;
}

/// Row content that differs for each `rowid`.
pub fn testContent(rowid: i64) [4]u8 {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, @truncate(@as(u64, @bitCast(rowid)) *% 0x9e3779b1), .big);
    return bytes;
}

/// Writes an index item. Use only lengths that do not overflow.
fn writeItem(writer: *std.Io.Writer, item: []const u8) void {
    std.debug.assert(item.len < 100);
    writer.writeByte(@intCast(item.len)) catch unreachable;
    writer.writeAll(item) catch unreachable;
}

/// Writes `node` to the usable part of the page. `start` is the offset of the tree header.
pub fn writeNode(bytes: *[test_page_size]u8, start: usize, node: Node) void {
    @memset(bytes[start..], 0);
    const kind: u8, const cell_count: usize, const right: ?u32 = switch (node) {
        .leaf => |rowids| .{ 13, rowids.len, null },
        .interior => |interior| .{ 5, interior.cells.len, interior.right },
        .index_leaf => .{ 10, 0, null },
        .index_interior => .{ 2, 0, 2 },
        .no_cells => |right| .{ 5, 0, right },
        .index_items => |items| .{ 10, items.len, null },
        .index_branch => |branch| .{ 2, branch.cells.len, branch.right },
        .rows => |rows| .{ 13, rows.len, null },
    };
    bytes[start] = kind;
    std.mem.writeInt(u16, bytes[start + 3 ..][0..2], @intCast(cell_count), .big);
    if (right) |child| std.mem.writeInt(u32, bytes[start + 8 ..][0..4], child, .big);
    const pointers = start + @as(usize, if (right == null) 8 else 12);
    var content: usize = test_usable_size;
    for (0..cell_count) |i| {
        var buffer: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        switch (node) {
            .leaf => |rowids| {
                const payload = testContent(rowids[i]);
                writer.writeByte(payload.len) catch unreachable;
                writeTestVarint(&writer, rowids[i]);
                writer.writeAll(&payload) catch unreachable;
            },
            .interior => |interior| {
                const child, const rowid = interior.cells[i];
                writer.writeInt(u32, child, .big) catch unreachable;
                writeTestVarint(&writer, rowid);
            },
            .index_items => |items| writeItem(&writer, items[i]),
            .index_branch => |branch| {
                const child, const item = branch.cells[i];
                writer.writeInt(u32, child, .big) catch unreachable;
                writeItem(&writer, item);
            },
            .rows => |rows| {
                std.debug.assert(rows[i].len < 100);
                writer.writeByte(@intCast(rows[i].len)) catch unreachable;
                writeTestVarint(&writer, @intCast(i + 1));
                writer.writeAll(rows[i]) catch unreachable;
            },
            .index_leaf, .index_interior, .no_cells => unreachable, // Has no cells.
        }
        // SQLite uses 4 bytes even for shorter cells.
        while (writer.end < 4) writer.writeByte(0) catch unreachable;
        const cell = writer.buffered();
        content -= cell.len;
        @memcpy(bytes[content..][0..cell.len], cell);
        std.mem.writeInt(u16, bytes[pointers + i * 2 ..][0..2], @intCast(content), .big);
    }
    std.mem.writeInt(u16, bytes[start + 5 ..][0..2], @intCast(content), .big);
}

const no_failure = std.math.maxInt(u64);

/// A file made of `Node`s, and a `Pager` that reads it.
pub const Fixture = struct {
    clock: mem_storage.ManualClock,
    prng: std.Random.DefaultPrng,
    mem: mem_storage.MemStorage,
    /// Makes a read fail on request.
    fault: FaultStorage,
    file: Storage,
    pager: Pager,

    /// How to build the file, and how to read it.
    pub const Options = struct {
        /// The tree on page 1, if any.
        first_page: ?Node = null,
        capacity: usize = max_depth,
        fail_read: u64 = no_failure,
    };

    /// Places `nodes` from page 2 on. `self` must not be moved while in use.
    pub fn init(self: *Fixture, nodes: []const Node, options: Options) !void {
        self.clock = .{};
        self.prng = .init(0);
        self.mem = .init(testing.allocator, self.clock.clock(), self.prng.random());
        errdefer self.mem.deinit();
        self.fault = .init(testing.allocator, .{ .n = options.fail_read, .options = .{ .op = .read } });
        const inner = try self.mem.open();
        {
            errdefer inner.close();
            var bytes: [test_page_size]u8 = @splat(0xff);
            if (options.first_page) |node| writeNode(&bytes, 100, node);
            try inner.writeAt(&bytes, 0);
            for (nodes, 1..) |node, i| {
                writeNode(&bytes, 0, node);
                try inner.writeAt(&bytes, i * test_page_size);
            }
            self.file = try self.fault.wrap(inner);
        }
        var header = std.mem.zeroes(Header);
        header.page_size = test_page_size;
        header.page_count = @intCast(nodes.len + 1);
        self.pager = .init(testing.allocator, self.file, header, options.capacity);
    }

    /// Return every borrowed page first.
    pub fn deinit(self: *Fixture) void {
        self.pager.deinit();
        self.file.close();
        self.mem.deinit();
    }

    /// A cursor on the table whose root is `root`.
    pub fn cursor(self: *Fixture, root: u32) Cursor {
        return .init(&self.pager, test_usable_size, root);
    }

    /// A cursor on the index whose root is `root`.
    pub fn indexCursor(self: *Fixture, root: u32) IndexCursor {
        return .init(&self.pager, test_usable_size, root);
    }

    /// The number of pages currently borrowed.
    pub fn borrowed(self: *Fixture) usize {
        var count: usize = 0;
        for (self.pager.frames.values()) |frame| count += @intFromBool(frame.borrows > 0);
        return count;
    }
};
