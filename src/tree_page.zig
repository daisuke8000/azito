//! Reads the header, the cells, and the freeblock list of a single tree page.
//!
//! It does not look outside the page: neither overflow pages nor child pages are followed. It does
//! not check whether cells overlap or whether the free space adds up.

const std = @import("std");
const number = @import("number.zig");
const Page = @import("pager.zig").Page;
const testing = std.testing;

/// The errors of reading a page.
pub const Error = error{
    /// The page is of an unknown kind, or has an offset or length outside the allowed range.
    Corrupt,
};

/// The kind of a page. The numbers are the values stored in the page header.
pub const Kind = enum(u8) {
    index_interior = 2,
    table_interior = 5,
    index_leaf = 10,
    table_leaf = 13,

    /// Whether pages of this kind have no children.
    pub fn isLeaf(self: Kind) bool {
        return switch (self) {
            .index_leaf, .table_leaf => true,
            .index_interior, .table_interior => false,
        };
    }

    /// The number of bytes in the header. Only interior pages have the number of a right child.
    fn headerLen(self: Kind) usize {
        return if (self.isLeaf()) 8 else 12;
    }
};

/// The part of one payload that is on this page.
pub const Payload = struct {
    /// The length, including the overflowing part.
    len: u32,
    /// The first part, which stays on the page. Points into the original page.
    local: []const u8,
    /// The number of the page where the overflowing part starts, or null if everything is on this
    /// page. The range is not checked.
    overflow_page: ?u32,
};

/// The range of the child page numbers is not checked.
pub const Cell = union(Kind) {
    index_interior: struct { left_child: u32, payload: Payload },
    table_interior: struct { left_child: u32, rowid: i64 },
    index_leaf: struct { payload: Payload },
    table_leaf: struct { rowid: i64, payload: Payload },
};

/// A cell and the space it takes on the page.
pub const PlacedCell = struct {
    cell: Cell,
    /// The offset from the start of the page.
    offset: usize,
    /// At least 4. SQLite uses 4 bytes even for shorter cells.
    len: usize,
};

/// One entry of the freeblock list.
pub const Freeblock = struct {
    /// The offset from the start of the page.
    offset: usize,
    /// The size, including the first 4 bytes. At least 4.
    len: usize,
};

/// A freeblock and the offset of the next one, as recorded in it.
pub const LinkedFreeblock = struct {
    block: Freeblock,
    /// 0 if there are no more. Neither its range nor its order is checked.
    next_offset: usize,
};

/// No cell or freeblock is smaller than this, because the first 4 bytes of a freeblock hold an
/// offset and a size.
pub const min_block_len = 4;

/// The longest payload that SQLite can handle.
const max_payload_len = std.math.maxInt(i32);

/// The original page is not copied, so keep it borrowed while this is in use.
pub const TreePage = struct {
    /// The usable part of the page, without the reserved bytes at the end.
    bytes: []const u8,
    kind: Kind,
    cell_count: u16,
    /// Where the array of cell pointers starts.
    pointers_offset: usize,
    /// Where the area of cells and freeblocks starts. Before it is the gap after the cell pointers.
    content_offset: usize,
    /// The offset of the first freeblock, or 0 if there is none.
    first_freeblock: u16,
    /// The total of the fragments that are too small for the freeblock list.
    fragmented_len: u8,
    /// The page number of the right child. null on a leaf. The range is not checked.
    right_child: ?u32,

    /// Checks only the header. Cells and the freeblock list are checked when they are read.
    /// `usable_size` is the value of `Header.usableSize`.
    pub fn init(page: Page, usable_size: u32) Error!TreePage {
        const bytes = page.bytes[0..usable_size];
        const start = page.treeHeaderOffset();
        const kind = std.enums.fromInt(Kind, bytes[start]) orelse return error.Corrupt;
        const cell_count = readU16(bytes, start + 3);
        const recorded_content = readU16(bytes, start + 5);
        const content_offset: usize = if (recorded_content == 0) 65536 else recorded_content;
        const pointers_offset = start + kind.headerLen();
        const pointers_end = pointers_offset + @as(usize, cell_count) * 2;
        if (content_offset < pointers_end or content_offset > bytes.len) return error.Corrupt;
        return .{
            .bytes = bytes,
            .kind = kind,
            .cell_count = cell_count,
            .pointers_offset = pointers_offset,
            .content_offset = content_offset,
            .first_freeblock = readU16(bytes, start + 1),
            .fragmented_len = bytes[start + 7],
            .right_child = if (kind.isLeaf()) null else readU32(bytes, start + 8),
        };
    }

    /// `index` counts from 0 and is less than `cell_count`.
    pub fn cell(self: TreePage, index: usize) Error!Cell {
        return (try self.placedCell(index)).cell;
    }

    /// Returns the same as `cell`, together with the space it takes. That space lies between the
    /// start of the content area and the usable size.
    pub fn placedCell(self: TreePage, index: usize) Error!PlacedCell {
        std.debug.assert(index < self.cell_count);
        const offset = readU16(self.bytes, self.pointers_offset + index * 2);
        try self.checkBlock(offset);
        var rest: Rest = .{ .bytes = self.bytes[offset..] };
        const found = try self.takeCell(&rest);
        const len = self.bytes.len - offset - rest.bytes.len;
        return .{ .cell = found, .offset = offset, .len = @max(len, min_block_len) };
    }

    fn takeCell(self: TreePage, rest: *Rest) Error!Cell {
        switch (self.kind) {
            .index_interior => {
                const left_child = try rest.takeU32();
                const len = try rest.takeVarint();
                return .{ .index_interior = .{ .left_child = left_child, .payload = try self.takePayload(rest, len.value) } };
            },
            .table_interior => {
                const left_child = try rest.takeU32();
                return .{ .table_interior = .{ .left_child = left_child, .rowid = (try rest.takeVarint()).signed() } };
            },
            .index_leaf => {
                const len = try rest.takeVarint();
                return .{ .index_leaf = .{ .payload = try self.takePayload(rest, len.value) } };
            },
            .table_leaf => {
                const len = try rest.takeVarint();
                const rowid = (try rest.takeVarint()).signed();
                return .{ .table_leaf = .{ .rowid = rowid, .payload = try self.takePayload(rest, len.value) } };
            },
        }
    }

    /// The freeblock that starts at `offset`. Checks only that it lies between the start of the
    /// content area and the usable size.
    pub fn freeblockAt(self: TreePage, offset: usize) Error!LinkedFreeblock {
        try self.checkBlock(offset);
        const len = readU16(self.bytes, offset + 2);
        if (len < min_block_len or len > self.bytes.len - offset) return error.Corrupt;
        return .{ .block = .{ .offset = offset, .len = len }, .next_offset = readU16(self.bytes, offset) };
    }

    /// Reads the freeblock list from its start.
    pub fn freeblocks(self: TreePage) FreeblockIterator {
        return .{ .page = self, .next_offset = self.first_freeblock };
    }

    /// The number of unused bytes: the gap between the cell pointers and the cells, the freeblocks,
    /// and the fragments.
    pub fn unusedLen(self: TreePage) Error!usize {
        const pointers_end = self.pointers_offset + @as(usize, self.cell_count) * 2;
        var total = self.content_offset - pointers_end + self.fragmented_len;
        var blocks = self.freeblocks();
        while (try blocks.next()) |block| total += block.len;
        return total;
    }

    /// Whether a cell or freeblock may start at `offset`.
    fn checkBlock(self: TreePage, offset: usize) Error!void {
        if (offset < self.content_offset or offset > self.bytes.len - min_block_len) return error.Corrupt;
    }

    /// Takes from the start of `rest` the part that is on this page, for a payload of length `len`.
    fn takePayload(self: TreePage, rest: *Rest, len: u64) Error!Payload {
        if (len > max_payload_len) return error.Corrupt;
        const payload_len: u32 = @intCast(len);
        const local_len = localLen(self.kind, @intCast(self.bytes.len), payload_len);
        const local = try rest.take(local_len);
        return .{
            .len = payload_len,
            .local = local,
            .overflow_page = if (local_len < payload_len) try rest.takeU32() else null,
        };
    }
};

/// Reads the freeblock list in order of increasing offset. The offset always increases, so even a
/// list that loops comes to an end.
pub const FreeblockIterator = struct {
    page: TreePage,
    /// The offset of the next freeblock, or 0 if there are no more.
    next_offset: usize,

    /// After an error this does not advance, and calling it again gives the same error.
    pub fn next(self: *FreeblockIterator) Error!?Freeblock {
        const offset = self.next_offset;
        if (offset == 0) return null;
        const found = try self.page.freeblockAt(offset);
        const following = found.next_offset;
        // SQLite always merges freeblocks that are less than 4 bytes apart.
        if (following != 0 and following < offset + found.block.len + min_block_len) return error.Corrupt;
        self.next_offset = following;
        return found.block;
    }
};

/// The bytes not read yet.
const Rest = struct {
    bytes: []const u8,

    fn take(self: *Rest, len: usize) Error![]const u8 {
        if (len > self.bytes.len) return error.Corrupt;
        defer self.bytes = self.bytes[len..];
        return self.bytes[0..len];
    }

    fn takeU32(self: *Rest) Error!u32 {
        return readU32(try self.take(4), 0);
    }

    fn takeVarint(self: *Rest) Error!number.Varint {
        const varint = number.readVarint(self.bytes) catch |err| switch (err) {
            error.Truncated => return error.Corrupt,
        };
        self.bytes = self.bytes[varint.len..];
        return varint;
    }
};

/// How much of a payload of length `payload_len` stays on the page. `usable_size` is at least 480.
fn localLen(kind: Kind, usable_size: u32, payload_len: u32) u32 {
    const max = switch (kind) {
        .table_leaf => usable_size - 35,
        .index_interior, .index_leaf => (usable_size - 12) * 64 / 255 - 23,
        .table_interior => unreachable, // Has no payload.
    };
    if (payload_len <= max) return payload_len;
    const min = (usable_size - 12) * 32 / 255 - 23;
    // The length that fills the overflow pages as exactly as possible.
    const filling = min + (payload_len - min) % (usable_size - 4);
    return if (filling <= max) filling else min;
}

fn readU16(bytes: []const u8, offset: usize) u16 {
    return std.mem.readInt(u16, bytes[offset..][0..2], .big);
}

fn readU32(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .big);
}

const test_page_size = 512;

/// A page for the tests. The reserved bytes are filled with 0xee.
const Sample = struct {
    buffer: [test_page_size]u8,
    number: u32,
    usable_size: u32,

    /// Places `cells` one after another, packed from the end of the page.
    fn init(kind: Kind, page_number: u32, reserved: u32, cells: []const []const u8) Sample {
        var self: Sample = .{ .buffer = @splat(0), .number = page_number, .usable_size = test_page_size - reserved };
        @memset(self.buffer[self.usable_size..], 0xee);
        const start = self.page().treeHeaderOffset();
        self.buffer[start] = @backingInt(kind);
        self.setU16(start + 3, cells.len);
        if (!kind.isLeaf()) @memcpy(self.buffer[start + 8 ..][0..4], "\x00\x00\x00\x63");
        var content: usize = self.usable_size;
        for (cells, 0..) |bytes, i| {
            content -= bytes.len;
            @memcpy(self.buffer[content..][0..bytes.len], bytes);
            self.setU16(start + kind.headerLen() + i * 2, content);
        }
        self.setU16(start + 5, content);
        return self;
    }

    fn page(self: *const Sample) Page {
        return .{ .number = self.number, .bytes = &self.buffer };
    }

    fn read(self: *const Sample) Error!TreePage {
        return .init(self.page(), self.usable_size);
    }

    fn setU16(self: *Sample, offset: usize, value: usize) void {
        std.mem.writeInt(u16, self.buffer[offset..][0..2], @intCast(value), .big);
    }

    /// Lowers the start of the content area to `content` and writes the freeblock list `blocks`.
    fn addFreeblocks(self: *Sample, content: usize, blocks: []const Freeblock) void {
        const start = self.page().treeHeaderOffset();
        self.setU16(start + 5, content);
        var link = start + 1;
        for (blocks) |block| {
            self.setU16(link, block.offset);
            self.setU16(block.offset + 2, block.len);
            link = block.offset;
        }
        self.setU16(link, 0);
    }
};

fn filler(comptime count: usize) *const [count]u8 {
    return comptime &@splat('s');
}

/// A leaf cell for a page with a usable size of 480, with the first part of a payload of length
/// 1000 and the overflow page number 7. M is 35, so 35 + (1000 - 35) % 476 = 48 bytes stay on the
/// page.
const spilled_table_cell = "\x87\x68\x05" ++ filler(48) ++ "\x00\x00\x00\x07";
const spilled_index_cell = "\x87\x68" ++ filler(48) ++ "\x00\x00\x00\x07";

test "tree_page: cells of every kind are read" {
    for ([_]u32{ 1, 2 }) |page_number| {
        const table_leaf = Sample.init(.table_leaf, page_number, 32, &.{ "\x03\xff\xff\xff\xff\xff\xff\xff\xff\xffabc", spilled_table_cell });
        const leaf = try table_leaf.read();
        try testing.expectEqual(.table_leaf, leaf.kind);
        try testing.expectEqual(2, leaf.cell_count);
        try testing.expectEqual(null, leaf.right_child);
        try testing.expectEqualDeep(Cell{ .table_leaf = .{
            .rowid = -1,
            .payload = .{ .len = 3, .local = "abc", .overflow_page = null },
        } }, try leaf.cell(0));
        try testing.expectEqualDeep(Cell{ .table_leaf = .{
            .rowid = 5,
            .payload = .{ .len = 1000, .local = filler(48), .overflow_page = 7 },
        } }, try leaf.cell(1));

        const index_leaf = Sample.init(.index_leaf, page_number, 32, &.{ "\x03abc", spilled_index_cell });
        try testing.expectEqualDeep(Cell{ .index_leaf = .{
            .payload = .{ .len = 3, .local = "abc", .overflow_page = null },
        } }, try (try index_leaf.read()).cell(0));
        try testing.expectEqualDeep(Cell{ .index_leaf = .{
            .payload = .{ .len = 1000, .local = filler(48), .overflow_page = 7 },
        } }, try (try index_leaf.read()).cell(1));

        const table_interior = Sample.init(.table_interior, page_number, 32, &.{"\x00\x00\x01\x02\x81\x00"});
        try testing.expectEqual(0x63, (try table_interior.read()).right_child);
        try testing.expectEqualDeep(Cell{ .table_interior = .{
            .left_child = 0x102,
            .rowid = 128,
        } }, try (try table_interior.read()).cell(0));

        const index_interior = Sample.init(.index_interior, page_number, 32, &.{"\x00\x00\x01\x02" ++ spilled_index_cell});
        try testing.expectEqual(0x63, (try index_interior.read()).right_child);
        try testing.expectEqualDeep(Cell{ .index_interior = .{
            .left_child = 0x102,
            .payload = .{ .len = 1000, .local = filler(48), .overflow_page = 7 },
        } }, try (try index_interior.read()).cell(0));
    }
}

test "tree_page: a placed cell covers its link to the overflow page, and never less than four bytes" {
    const short = "\x01\x05a\x00";
    const sample = Sample.init(.table_leaf, 2, 32, &.{ short, spilled_table_cell });
    const page = try sample.read();
    for ([_]usize{ short.len, spilled_table_cell.len }, [_]usize{ 480 - short.len, 480 - short.len - spilled_table_cell.len }, 0..) |len, offset, i| {
        const placed = try page.placedCell(i);
        try testing.expectEqual(offset, placed.offset);
        try testing.expectEqual(len, placed.len);
        try testing.expectEqualDeep(try page.cell(i), placed.cell);
    }
}

test "tree_page: the local length follows the file format at its edges" {
    const Case = struct { kind: Kind, usable_size: u32, payload_len: u32, local_len: u32 };
    for ([_]Case{
        .{ .kind = .table_leaf, .usable_size = 512, .payload_len = 0, .local_len = 0 },
        .{ .kind = .table_leaf, .usable_size = 512, .payload_len = 477, .local_len = 477 },
        .{ .kind = .table_leaf, .usable_size = 512, .payload_len = 478, .local_len = 39 },
        .{ .kind = .table_leaf, .usable_size = 512, .payload_len = 985, .local_len = 477 },
        .{ .kind = .table_leaf, .usable_size = 512, .payload_len = 986, .local_len = 39 },
        .{ .kind = .index_leaf, .usable_size = 512, .payload_len = 102, .local_len = 102 },
        .{ .kind = .index_leaf, .usable_size = 512, .payload_len = 103, .local_len = 39 },
        .{ .kind = .index_interior, .usable_size = 512, .payload_len = 610, .local_len = 102 },
        .{ .kind = .index_interior, .usable_size = 512, .payload_len = 611, .local_len = 39 },
        .{ .kind = .table_leaf, .usable_size = 65536, .payload_len = 65501, .local_len = 65501 },
        .{ .kind = .table_leaf, .usable_size = 65536, .payload_len = 65502, .local_len = 8199 },
    }) |case| {
        errdefer std.debug.print("{any}\n", .{case});
        try testing.expectEqual(case.local_len, localLen(case.kind, case.usable_size, case.payload_len));
    }
}

test "tree_page: unused bytes are the gap, the freeblocks and the fragments" {
    for ([_]u32{ 1, 2 }) |page_number| {
        var sample = Sample.init(.table_leaf, page_number, 12, &.{"\x02\x01ab"});
        const start = sample.page().treeHeaderOffset();
        try testing.expectEqual(500 - 4 - (start + 8 + 2), try (try sample.read()).unusedLen());

        const blocks = [_]Freeblock{ .{ .offset = 400, .len = 10 }, .{ .offset = 420, .len = 4 }, .{ .offset = 428, .len = 60 } };
        sample.addFreeblocks(396, &blocks);
        sample.buffer[start + 7] = 3;
        const page = try sample.read();
        try testing.expectEqual(396 - (start + 8 + 2) + 10 + 4 + 60 + 3, try page.unusedLen());
        var found = page.freeblocks();
        for (blocks) |block| try testing.expectEqual(block, (try found.next()).?);
        try testing.expectEqual(null, try found.next());
        try testing.expectEqual(null, try found.next());
    }
}

test "tree_page: a content start of zero means 65536" {
    const bytes = try testing.allocator.alloc(u8, 65536);
    defer testing.allocator.free(bytes);
    @memset(bytes, 0);
    bytes[0] = @backingInt(Kind.table_leaf);
    const page: Page = .{ .number = 2, .bytes = bytes };
    try testing.expectEqual(65536 - 8, try (try TreePage.init(page, 65536)).unusedLen());
    // With reserved bytes, 65536 is outside the usable part.
    try testing.expectError(error.Corrupt, TreePage.init(page, 65536 - 12));
}

test "tree_page: broken headers are errors" {
    const good = Sample.init(.table_leaf, 2, 12, &.{"\x02\x01ab"});
    _ = try good.read();
    for (0..256) |byte| {
        var sample = good;
        sample.buffer[0] = @intCast(byte);
        switch (byte) {
            2, 5, 10, 13 => _ = try sample.read(),
            else => try testing.expectError(error.Corrupt, sample.read()),
        }
    }
    const Case = struct { offset: usize, value: u16 };
    for ([_]Case{
        .{ .offset = 3, .value = 245 }, // The cell pointers run into the content area.
        .{ .offset = 3, .value = 0xffff },
        .{ .offset = 5, .value = 9 }, // The content area starts inside the cell pointers.
        .{ .offset = 5, .value = 501 }, // It starts in the reserved bytes.
        .{ .offset = 5, .value = 0 },
    }) |case| {
        errdefer std.debug.print("{any}\n", .{case});
        var sample = good;
        sample.setU16(case.offset, case.value);
        try testing.expectError(error.Corrupt, sample.read());
    }
}

test "tree_page: broken cells are errors" {
    // Cell offsets. The content area starts at 496, and the usable size is 500.
    for ([_]u16{ 0, 8, 495, 497, 500, 511, 512, 0xffff }) |offset| {
        errdefer std.debug.print("offset {d}\n", .{offset});
        var sample = Sample.init(.table_leaf, 2, 12, &.{"\x02\x01ab"});
        sample.setU16(8, offset);
        try testing.expectError(error.Corrupt, (try sample.read()).cell(0));
    }
    const Case = struct { kind: Kind, cell: []const u8 };
    for ([_]Case{
        .{ .kind = .table_leaf, .cell = "\x03\x01ab" }, // The payload runs into the reserved bytes.
        .{ .kind = .table_leaf, .cell = "\x02\x81\x81\x81" }, // The page ends in the middle of the rowid.
        .{ .kind = .table_leaf, .cell = "\x81\x81\x81\x81" },
        .{ .kind = .table_leaf, .cell = "\x87\x68\x05abc" }, // The part of an overflowing payload that belongs on the page is cut short.
        .{ .kind = .table_leaf, .cell = "\xff\xff\xff\xff\xff\xff\xff\xff\xff\x01ab" },
        .{ .kind = .table_leaf, .cell = "\x90\x80\x80\x80\x02\x01ab" }, // A length that would be 2 if only its lower 32 bits were used.
        .{ .kind = .index_leaf, .cell = "\x04abc" },
        .{ .kind = .index_leaf, .cell = "\x87\x68" ++ filler(40) },
        .{ .kind = .table_interior, .cell = "\x00\x00\x00\x01" }, // No rowid.
        .{ .kind = .index_interior, .cell = "\x00\x00\x00\x01" },
        .{ .kind = .index_interior, .cell = "\x00\x00\x00\x01\x02a" },
    }) |case| {
        errdefer std.debug.print("{t} {x}\n", .{ case.kind, case.cell });
        const sample = Sample.init(case.kind, 2, 12, &.{case.cell});
        try testing.expectError(error.Corrupt, (try sample.read()).cell(0));
    }
    // The page ends in the middle of the overflow page number.
    for (1..5) |cut| {
        const sample = Sample.init(.table_leaf, 2, 32, &.{spilled_table_cell[0 .. spilled_table_cell.len - cut]});
        try testing.expectError(error.Corrupt, (try sample.read()).cell(0));
    }
}

test "tree_page: broken freeblock lists are errors" {
    // The content area starts at 396, and the usable size is 500. The freeblocks are 10 bytes from
    // 400 and 20 bytes from 420.
    const Case = struct { offset: usize, value: u16 };
    for ([_]Case{
        .{ .offset = 1, .value = 395 }, // Before the start of the content area.
        .{ .offset = 1, .value = 497 }, // The first 4 bytes do not fit.
        .{ .offset = 1, .value = 0xffff },
        .{ .offset = 400, .value = 400 }, // A loop back to itself.
        .{ .offset = 420, .value = 400 }, // A loop back to an earlier one.
        .{ .offset = 400, .value = 409 }, // They overlap.
        .{ .offset = 400, .value = 413 }, // The gap is too narrow.
        .{ .offset = 402, .value = 0 },
        .{ .offset = 402, .value = 3 },
        .{ .offset = 422, .value = 81 }, // It runs into the reserved bytes.
        .{ .offset = 422, .value = 0xffff },
    }) |case| {
        errdefer std.debug.print("{any}\n", .{case});
        var sample = Sample.init(.table_leaf, 2, 12, &.{"\x02\x01ab"});
        sample.addFreeblocks(396, &.{ .{ .offset = 400, .len = 10 }, .{ .offset = 420, .len = 20 } });
        _ = try (try sample.read()).unusedLen();
        sample.setU16(case.offset, case.value);
        const page = try sample.read();
        try testing.expectError(error.Corrupt, page.unusedLen());
        var blocks = page.freeblocks();
        while (blocks.next()) |block| try testing.expect(block != null) else |_| {}
        try testing.expectError(error.Corrupt, blocks.next());
    }
}

/// Reads every cell and freeblock, even if some are broken. Also checks that everything returned
/// lies inside the usable part. Returns true if nothing is broken.
fn readWhole(sample: *const Sample) !bool {
    const page = sample.read() catch return false;
    var sound = true;
    const usable = sample.buffer[0..sample.usable_size];
    for (0..page.cell_count) |i| {
        const cell = page.cell(i) catch {
            sound = false;
            continue;
        };
        const payload = switch (cell) {
            .table_interior => continue,
            inline else => |c| c.payload,
        };
        const offset = @intFromPtr(payload.local.ptr) - @intFromPtr(usable.ptr);
        try testing.expect(offset >= page.content_offset and offset <= usable.len);
        try testing.expect(payload.local.len <= usable.len - offset);
        try testing.expectEqual(payload.local.len < payload.len, payload.overflow_page != null);
    }
    var blocks = page.freeblocks();
    var count: usize = 0;
    while (blocks.next() catch return false) |block| {
        try testing.expect(block.offset >= page.content_offset and block.len <= usable.len - block.offset);
        count += 1;
        try testing.expect(count <= usable.len / min_block_len);
    }
    _ = try page.unusedLen();
    return sound;
}

test "tree_page: a hundred thousand randomly broken pages end with cells or an error" {
    // Every kind has overflowing cells and a freeblock list, both on page 1 and on another page.
    var samples: [8]Sample = undefined;
    for (std.enums.values(Kind), 0..) |kind, i| {
        for (0..2) |j| {
            const cells: []const []const u8 = switch (kind) {
                .table_leaf => &.{ "\x02\x01ab", spilled_table_cell, "\x0c\x02abcdefghijkl", "\x00\x03\x00\x00" },
                .index_leaf => &.{ "\x03abc", spilled_index_cell, "\x0cabcdefghijkl", "\x00\x00\x00\x00" },
                .table_interior => &.{ "\x00\x00\x00\x03\x05", "\x00\x00\x00\x04\x81\x00", "\x00\x00\x00\x05\xff\xff\x7f" },
                .index_interior => &.{ "\x00\x00\x00\x03\x03abc", "\x00\x00\x00\x04" ++ spilled_index_cell },
            };
            const sample = &samples[i * 2 + j];
            sample.* = .init(kind, @intCast(j + 1), 32, cells);
            sample.addFreeblocks(300, &.{ .{ .offset = 300, .len = 8 }, .{ .offset = 320, .len = 4 }, .{ .offset = 340, .len = 30 } });
            try testing.expect(try readWhole(sample));
        }
    }

    var prng: std.Random.DefaultPrng = .init(0);
    const random = prng.random();
    var sound: usize = 0;
    var corrupt: usize = 0;
    for (0..100_000) |round| {
        errdefer std.debug.print("round {d}\n", .{round});
        var sample = samples[round % samples.len];
        const start = sample.page().treeHeaderOffset();
        for (0..random.intRangeAtMost(usize, 1, 4)) |_| {
            // Pick from the header and the cell pointers, from the freeblocks and the cells, or
            // from the whole page, so that the changes are likely to hit something that is read.
            const offset = switch (random.uintLessThan(u8, 3)) {
                0 => start + random.uintLessThan(usize, 20),
                1 => random.intRangeLessThan(usize, 300, test_page_size),
                else => random.uintLessThan(usize, test_page_size),
            };
            sample.buffer[offset] = random.int(u8);
        }
        if (try readWhole(&sample)) sound += 1 else corrupt += 1;
    }
    try testing.expect(sound > 1000);
    try testing.expect(corrupt > 1000);
}
