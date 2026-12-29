//! Tests of `data_gen.zig`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;
const data_gen = @import("data_gen.zig");
const dump = @import("dump.zig");
const oracle = @import("sqlite3.zig");
const Workspace = @import("workspace.zig").Workspace;

/// The fixed seeds run from 0 up to this number.
const seed_count = 50;
const time_limit: Io.Duration = .fromSeconds(60);

test "data_gen: the same seed makes the same script" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (0..seed_count + 1) |i| {
        const seed: u64 = if (i == seed_count) std.math.maxInt(u64) else i;
        const first = try data_gen.generate(arena.allocator(), seed);
        const second = try data_gen.generate(arena.allocator(), seed);
        try testing.expectEqualStrings(first.sql, second.sql);
        try testing.expectEqual(first.config, second.config);
    }
}

test "data_gen: different seeds make different rows" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // Seeds that are 135 apart, so they have the same settings.
    const a = try data_gen.generate(arena.allocator(), 0);
    const b = try data_gen.generate(arena.allocator(), 135);
    try testing.expectEqual(a.config, b.config);
    try testing.expect(!std.mem.eql(u8, a.sql, b.sql));
}

test "data_gen: the fixed seeds make sound files with every setting in time" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            const started = Io.Clock.awake.now(space.io);
            const default_reserve = try defaultReserve(space, sqlite3);

            var page_sizes: [data_gen.page_sizes.len]bool = @splat(false);
            var encodings: std.EnumSet(data_gen.Encoding) = .empty;
            var auto_vacuums: std.EnumSet(data_gen.AutoVacuum) = .empty;
            var reserves: [data_gen.reserves.len]bool = @splat(false);
            for (0..seed_count) |seed| {
                errdefer std.debug.print("seed {d}\n", .{seed});
                // Count the settings found in the files that were made, not the ones that were asked for.
                const actual = try checkSeed(space, sqlite3, seed, default_reserve);
                for (&page_sizes, data_gen.page_sizes) |*seen, page_size| {
                    if (actual.page_size == page_size) seen.* = true;
                }
                encodings.insert(actual.encoding);
                auto_vacuums.insert(actual.auto_vacuum);
                for (&reserves, data_gen.reserves) |*seen, reserve| {
                    if (actual.reserve == reserve orelse default_reserve) seen.* = true;
                }
            }
            for (page_sizes) |seen| try testing.expect(seen);
            try testing.expect(encodings.eql(.full));
            try testing.expect(auto_vacuums.eql(.full));
            for (reserves) |seen| try testing.expect(seen);

            const elapsed = started.durationTo(Io.Clock.awake.now(space.io));
            if (elapsed.nanoseconds < time_limit.nanoseconds) return;
            std.debug.print("{d} seeds took {d} s\n", .{ seed_count, elapsed.toSeconds() });
            return error.TooSlow;
        }
    }.run);
}

/// Makes the file of one seed, and checks its settings, integrity and contents. Returns the settings found in the file.
fn checkSeed(space: Workspace, sqlite3: oracle.Sqlite3, seed: u64, default_reserve: u8) !data_gen.Config {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var log: Io.Writer.Allocating = .init(arena);
    errdefer std.debug.print("{s}", .{log.written()});

    const made = try data_gen.create(arena, space, sqlite3, seed, &log.writer);
    var expected = made.script.config;
    expected.reserve = expected.reserve orelse default_reserve;
    const actual = try readConfig(space, made.database);
    try testing.expectEqual(expected, actual);

    try dump.checkIntegrity(arena, space, sqlite3, made.database, &log.writer);
    for (made.script.tables) |table| {
        try expectContents(try dump.dumpTable(arena, space, sqlite3, made.database, table, &log.writer));
    }
    return actual;
}

/// Reads the settings from the header of the file. `reserve` is always the actual number of bytes.
fn readConfig(space: Workspace, database: []const u8) !data_gen.Config {
    var buffer: [100]u8 = undefined;
    const header = try space.dir.readFile(space.io, database, &buffer);
    try testing.expectEqual(buffer.len, header.len);
    const page_size = std.mem.readInt(u16, buffer[16..18], .big);
    const has_auto_vacuum = std.mem.readInt(u32, buffer[52..56], .big) != 0;
    const is_incremental = std.mem.readInt(u32, buffer[64..68], .big) != 0;
    return .{
        // 65536 does not fit in 2 bytes, so the format writes it as 1.
        .page_size = if (page_size == 1) 65536 else page_size,
        .encoding = switch (std.mem.readInt(u32, buffer[56..60], .big)) {
            1 => .utf8,
            2 => .utf16le,
            3 => .utf16be,
            else => return error.UnexpectedEncoding,
        },
        .auto_vacuum = if (!has_auto_vacuum) .none else if (is_incremental) .incremental else .full,
        .reserve = buffer[20],
    };
}

/// How many bytes this sqlite3 reserves when nothing is asked for.
fn defaultReserve(space: Workspace, sqlite3: oracle.Sqlite3) !u8 {
    const result = try sqlite3.run(space, "default.db", &.{"CREATE TABLE t(x);"}, .{});
    defer result.deinit(space.gpa);
    try testing.expect(result.term.success());
    return (try readConfig(space, "default.db")).reserve.?;
}

/// Checks that the dump of a table has integers of every width, the chosen rowids, empty text and an empty blob, reals and NULL.
fn expectContents(text: []const u8) !void {
    errdefer std.debug.print("{s}", .{text});
    // Positive and negative for each width.
    var widths: [data_gen.integer_widths.len][2]bool = @splat(@splat(false));
    const rowids = [_]i64{ std.math.minInt(i64), -1, 0, std.math.maxInt(i64) };
    var has_rowid: [rowids.len]bool = @splat(false);
    const fixed = [_][]const u8{ "text:", "blob:", "null", "integer:0", "integer:1", "real:BFB999999999999A" };
    var has_fixed: [fixed.len]bool = @splat(false);

    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, '|');
        const rowid = try std.fmt.parseInt(i64, fields.first(), 10);
        for (&has_rowid, rowids) |*seen, wanted| {
            if (rowid == wanted) seen.* = true;
        }
        while (fields.next()) |field| {
            for (&has_fixed, fixed) |*seen, wanted| {
                if (std.mem.eql(u8, field, wanted)) seen.* = true;
            }
            const digits = std.mem.cutPrefix(u8, field, "integer:") orelse continue;
            // The column that is an alias of the rowid does not store its value in the row, so it does not count.
            if (std.mem.eql(u8, digits, line[0..std.mem.findScalar(u8, line, '|').?])) continue;
            const value = try std.fmt.parseInt(i64, digits, 10);
            for (&widths, data_gen.integer_widths) |*seen, width| {
                if (width.contains(value)) seen[@intFromBool(value < 0)] = true;
            }
        }
    }
    for (widths) |signs| try testing.expectEqual([2]bool{ true, true }, signs);
    for (has_rowid) |seen| try testing.expect(seen);
    for (has_fixed) |seen| try testing.expect(seen);
}

test "data_gen: integer widths follow the file format" {
    const Case = struct { value: i64, bytes: u8 };
    for ([_]Case{
        .{ .value = 0, .bytes = 1 },
        .{ .value = 127, .bytes = 1 },
        .{ .value = -128, .bytes = 1 },
        .{ .value = 128, .bytes = 2 },
        .{ .value = -129, .bytes = 2 },
        .{ .value = 32768, .bytes = 3 },
        .{ .value = 8388608, .bytes = 4 },
        .{ .value = -8388609, .bytes = 4 },
        .{ .value = 2147483648, .bytes = 6 },
        .{ .value = 140737488355327, .bytes = 6 },
        .{ .value = -140737488355329, .bytes = 8 },
        .{ .value = std.math.maxInt(i64), .bytes = 8 },
        .{ .value = std.math.minInt(i64), .bytes = 8 },
    }) |case| {
        for (data_gen.integer_widths) |width| {
            try testing.expectEqual(width.bytes == case.bytes, width.contains(case.value));
        }
    }
}
