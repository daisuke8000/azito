//! A small database file made of tables. Used only from the tests of `database.zig` and `query.zig`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const header_reader = @import("header.zig");
const mem_storage = @import("mem_storage.zig");
const number = @import("number.zig");
const Storage = @import("storage.zig").Storage;
const tree_fixture = @import("tree_fixture.zig");
const testing = std.testing;

/// A small file made of tables.
pub const Fixture = struct {
    clock: mem_storage.ManualClock,
    prng: std.Random.DefaultPrng,
    mem: mem_storage.MemStorage,
    file: Storage,

    /// The statement that created the table, and its tree. The trees are placed in order from page
    /// 2 on.
    pub const TableSource = struct { sql: []const u8, node: tree_fixture.Node = .{ .rows = &.{} } };

    /// Every table gets a one-letter name: `t`, `u`, and so on. `self` must not be moved while in use.
    pub fn init(self: *Fixture, tables: []const TableSource) !void {
        self.clock = .{};
        self.prng = .init(0);
        self.mem = .init(testing.allocator, self.clock.clock(), self.prng.random());
        errdefer self.mem.deinit();
        self.file = try self.mem.open();
        errdefer self.file.close();
        if (tables.len == 0) return;

        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const rows = try arena.allocator().alloc([]const u8, tables.len);
        var bytes: [tree_fixture.test_page_size]u8 = @splat(0);
        for (rows, tables, 0..) |*row, source, i| {
            row.* = try schemaRow(arena.allocator(), "tuvw"[i..][0..1], @intCast(i + 2), source.sql);
            tree_fixture.writeNode(&bytes, 0, source.node);
            try self.file.writeAt(&bytes, (i + 1) * bytes.len);
        }
        tree_fixture.writeNode(&bytes, header_reader.len, .{ .rows = rows });
        @memset(bytes[0..header_reader.len], 0);
        bytes[0..16].* = "SQLite format 3\x00".*;
        std.mem.writeInt(u16, bytes[16..18], bytes.len, .big);
        bytes[18..24].* = .{ 1, 1, tree_fixture.test_page_size - tree_fixture.test_usable_size, 64, 32, 32 };
        try self.file.writeAt(&bytes, 0);
    }

    /// The row of a table in `sqlite_schema`.
    fn schemaRow(arena: Allocator, name: []const u8, root: u8, sql: []const u8) ![]const u8 {
        var row: std.ArrayList(u8) = .empty;
        try row.appendSlice(arena, &.{ 0, 13 + 2 * 5, 15, 15, 1 });
        var buffer: [number.max_varint_len]u8 = undefined;
        try row.appendSlice(arena, number.writeVarint(&buffer, 13 + 2 * sql.len));
        row.items[0] = @intCast(row.items.len);
        try row.print(arena, "table{s}{s}{c}{s}", .{ name, name, root, sql });
        return row.items;
    }

    /// Close every other handle first.
    pub fn deinit(self: *Fixture) void {
        self.file.close();
        self.mem.deinit();
    }
};
