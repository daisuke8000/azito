//! Tests that compare the values that `azito.header` reads with `.dbinfo` and the pragmas of the real sqlite3.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;
const azito = @import("azito");
const data_gen = @import("data_gen.zig");
const dump = @import("dump.zig");
const fixtures_tests = @import("fixtures_tests.zig");
const oracle = @import("sqlite3.zig");
const seeds = @import("seeds.zig");
const Header = azito.header.Header;
const Workspace = @import("workspace.zig").Workspace;

fn readHeader(space: Workspace, database: []const u8) !?Header {
    var clock: azito.ManualClock = .{};
    var prng: std.Random.DefaultPrng = .init(0);
    const files: azito.OsStorage = .init(space.gpa, space.io, space.dir, database, clock.clock(), prng.random());
    const file = try files.open();
    defer file.close();
    return azito.header.read(file);
}

/// The value of a line of `.dbinfo`, without an explanation such as the one in `text encoding: 1 (utf8)`.
fn infoValue(info: []const u8, label: []const u8) !u32 {
    var lines = std.mem.tokenizeScalar(u8, info, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, label) or !std.mem.startsWith(u8, line[label.len..], ":")) continue;
        var words = std.mem.tokenizeScalar(u8, line[label.len + 1 ..], ' ');
        return std.fmt.parseInt(u32, words.next() orelse return error.UnexpectedOutput, 10);
    }
    std.debug.print("no \"{s}\" in .dbinfo\n", .{label});
    return error.UnexpectedOutput;
}

/// The answer of `PRAGMA encoding`.
fn encodingName(encoding: azito.header.TextEncoding) []const u8 {
    return switch (encoding) {
        .utf8 => "UTF-8",
        .utf16le => "UTF-16le",
        .utf16be => "UTF-16be",
    };
}

/// Reads the header of `database`, which has tables, and checks that it agrees with sqlite3.
fn expectSameAnswers(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, database: []const u8, log: *Io.Writer) !Header {
    const header = (try readHeader(space, database)).?;

    const info = try dump.query(arena, space, sqlite3, database, ".dbinfo", log);
    const encoding = header.text_encoding.?;
    for ([_]struct { []const u8, u32 }{
        .{ "database page size", header.page_size },
        .{ "write format", header.write_version },
        .{ "read format", header.read_version },
        .{ "reserved bytes", header.reserved },
        .{ "file change counter", header.change_counter },
        .{ "database page count", header.page_count },
        .{ "freelist page count", header.freelist_count },
        .{ "schema cookie", header.schema_cookie },
        .{ "schema format", header.schema_format },
        .{ "default cache size", @bitCast(header.default_cache_size) },
        .{ "autovacuum top root", header.largest_root_page },
        .{ "incremental vacuum", @intFromBool(header.incremental_vacuum) },
        .{ "text encoding", switch (encoding) {
            .utf8 => 1,
            .utf16le => 2,
            .utf16be => 3,
        } },
        .{ "user version", @bitCast(header.user_version) },
        .{ "application id", @bitCast(header.application_id) },
        .{ "software version", header.sqlite_version },
    }) |field| {
        errdefer std.debug.print("{s}\n", .{field[0]});
        try testing.expectEqual(try infoValue(info, field[0]), field[1]);
    }

    const pragmas = try dump.query(arena, space, sqlite3, database,
        \\PRAGMA page_size; PRAGMA page_count; PRAGMA freelist_count; PRAGMA schema_version;
        \\PRAGMA auto_vacuum; PRAGMA encoding; PRAGMA user_version; PRAGMA application_id; PRAGMA journal_mode;
    , log);
    const expected = try std.fmt.allocPrint(arena, "{d}\n{d}\n{d}\n{d}\n{d}\n{s}\n{d}\n{d}\n{s}\n", .{
        header.page_size,
        header.page_count,
        header.freelist_count,
        header.schema_cookie,
        @as(u32, switch (header.autoVacuum()) {
            .none => 0,
            .full => 1,
            .incremental => 2,
        }),
        encodingName(encoding),
        header.user_version,
        header.application_id,
        @as([]const u8, if (header.read_version == 2) "wal" else "delete"),
    });
    try testing.expectEqualStrings(pragmas, expected);
    return header;
}

test "header: the fixed seeds give the answers of sqlite3" {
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
                const header = try expectSameAnswers(arena, space, sqlite3, made.database, &log.writer);
                // Besides the answers of sqlite3, compare with the settings that were asked for.
                const config = made.script.config;
                try testing.expectEqual(config.page_size, header.page_size);
                if (config.reserve) |reserve| try testing.expectEqual(reserve, header.reserved);
                try space.dir.deleteFile(space.io, made.database);
            }
        }
    }.run);
}

test "header: the fixtures give the answers of sqlite3" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            for (try fixtures_tests.listFixtures(arena)) |fixture| {
                var log: Io.Writer.Allocating = .init(arena);
                errdefer std.debug.print("{s}: {s}\n", .{ fixture.name, log.written() });
                try space.dir.writeFile(space.io, .{ .sub_path = "copy.db", .data = try fixture.read(arena, "db") });
                _ = try expectSameAnswers(arena, space, sqlite3, "copy.db", &log.writer);
            }
        }
    }.run);
}

fn createDatabase(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, database: []const u8, sql: []const u8, log: *Io.Writer) !void {
    try space.dir.writeFile(space.io, .{ .sub_path = database, .data = "" });
    _ = try dump.query(arena, space, sqlite3, database, sql, log);
}

test "header: values that the seeds leave at zero give the answers of sqlite3" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}", .{log.written()});
            try createDatabase(arena, space, sqlite3, "values.db",
                \\PRAGMA journal_mode = wal; CREATE TABLE t(x);
                \\PRAGMA user_version = -5; PRAGMA application_id = -2147483647; PRAGMA default_cache_size = 1234;
            , &log.writer);
            const header = try expectSameAnswers(arena, space, sqlite3, "values.db", &log.writer);
            try testing.expectEqual(-5, header.user_version);
            try testing.expectEqual(-2147483647, header.application_id);
            try testing.expectEqual(1234, header.default_cache_size);
            try testing.expectEqual(2, header.write_version);
            try testing.expectEqual(2, header.read_version);
        }
    }.run);
}

test "header: a database without tables is accepted" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}", .{log.written()});
            try createDatabase(arena, space, sqlite3, "empty.db", "SELECT 1;", &log.writer);
            try testing.expectEqual(null, try readHeader(space, "empty.db"));

            try createDatabase(arena, space, sqlite3, "no-tables.db", "PRAGMA user_version = 7;", &log.writer);
            const header = (try readHeader(space, "no-tables.db")).?;
            try testing.expectEqual(0, header.schema_format);
            try testing.expectEqual(null, header.text_encoding);
            try testing.expectEqual(7, header.user_version);
            try testing.expectEqual(1, header.page_count);
        }
    }.run);
}

test "header: sqlite3 counts the pages of a cut or stale file the same way" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var log: Io.Writer.Allocating = .init(arena);
            errdefer std.debug.print("{s}", .{log.written()});
            try createDatabase(arena, space, sqlite3, "whole.db",
                \\PRAGMA page_size = 512; CREATE TABLE a(x); CREATE TABLE b(x); CREATE TABLE c(x);
            , &log.writer);
            const whole = try space.dir.readFileAlloc(space.io, "whole.db", arena, .limited(1024 * 1024));
            try testing.expectEqual(4 * 512, whole.len);

            // The count at offset 28, whether the number at offset 92 is the same as the one at 24, and the size of the file.
            for ([_]struct { recorded: u32, current: bool, size: usize, count: ?u32 }{
                .{ .recorded = 4, .current = true, .size = 4 * 512, .count = 4 },
                .{ .recorded = 4, .current = true, .size = 5 * 512, .count = 4 },
                .{ .recorded = 4, .current = true, .size = 4 * 512 - 1, .count = 4 },
                .{ .recorded = 4, .current = true, .size = 3 * 512, .count = null },
                .{ .recorded = 5, .current = true, .size = 4 * 512, .count = null },
                .{ .recorded = 0, .current = true, .size = 4 * 512, .count = 4 },
                .{ .recorded = 99, .current = false, .size = 4 * 512, .count = 4 },
                .{ .recorded = 2, .current = false, .size = 4 * 512 + 1, .count = 5 },
            }) |case| {
                errdefer std.debug.print("{any}\n", .{case});
                const bytes = try arena.alloc(u8, case.size);
                @memset(bytes, 0);
                const kept = @min(whole.len, case.size);
                @memcpy(bytes[0..kept], whole[0..kept]);
                std.mem.writeInt(u32, bytes[28..32], case.recorded, .big);
                if (!case.current) bytes[95] +%= 1;
                try space.dir.writeFile(space.io, .{ .sub_path = "case.db", .data = bytes });

                const sql = "PRAGMA page_count; SELECT count(*) FROM sqlite_schema;";
                if (case.count) |count| {
                    try testing.expectEqual(count, (try readHeader(space, "case.db")).?.page_count);
                    const output = try dump.query(arena, space, sqlite3, "case.db", sql, &log.writer);
                    try testing.expectEqualStrings(try std.fmt.allocPrint(arena, "{d}\n3\n", .{count}), output);
                } else {
                    try testing.expectError(error.Corrupt, readHeader(space, "case.db"));
                    var ignored: Io.Writer.Allocating = .init(arena);
                    try testing.expectError(error.Sqlite3Failed, dump.query(arena, space, sqlite3, "case.db", sql, &ignored.writer));
                }
            }
        }
    }.run);
}
