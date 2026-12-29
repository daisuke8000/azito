//! Tests of the databases in `test/fixtures`.
//!
//! Each one is a set of `NAME.sql` (how to make it), `NAME.db` and `NAME.dump` (written by `dump.dumpDatabase`),
//! and `SHA256SUMS` records the hash of the `.db`. The originals are only read. sqlite3 always gets a copy in a temporary folder.
//!
//! To add one, run these two commands in `test/fixtures`. If you then run `zig build test-oracle` without the `.dump`,
//! it leaves `NAME.dump` in the temporary folder that it keeps. Check its contents, then put it here.
//!
//!     sqlite3 -init /dev/null -batch -bail NAME.db ".read NAME.sql"
//!     sha256sum *.db > SHA256SUMS

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;
const testing = std.testing;
const dump = @import("dump.zig");
const fake_sqlite3 = @import("fake.zig");
const oracle = @import("sqlite3.zig");
const Workspace = @import("workspace.zig").Workspace;

/// `zig build` runs the tests in the root of the repository.
const fixtures_path = "test/fixtures";
const sums_name = "SHA256SUMS";
const total_limit = 4 * 1024 * 1024;

/// Shapes that must each be in at least one file.
const Shape = enum {
    reserved_0,
    reserved_12,
    utf_8,
    utf_16le,
    utf_16be,
    page_512,
    page_65536,
    without_rowid,
    auto_vacuum_full,
    auto_vacuum_incremental,
    first_page_interior,
    /// There are at least two trunk pages in the freelist.
    freelist_trunks,
};

pub const Fixture = struct {
    /// The name without an extension.
    name: []const u8,
    sha256: [Sha256.digest_length]u8,

    pub fn read(self: Fixture, arena: Allocator, extension: []const u8) ![]const u8 {
        const path = try std.fmt.allocPrint(arena, fixtures_path ++ "/{s}.{s}", .{ self.name, extension });
        return Io.Dir.cwd().readFileAlloc(testing.io, path, arena, .limited(total_limit)) catch |err| {
            std.debug.print("cannot read {s}: {t}\n", .{ path, err });
            return err;
        };
    }
};

/// Returns every line of the recorded sums.
pub fn listFixtures(arena: Allocator) ![]const Fixture {
    const text = try Io.Dir.cwd().readFileAlloc(testing.io, fixtures_path ++ "/" ++ sums_name, arena, .limited(total_limit));
    var fixtures: std.ArrayList(Fixture) = .empty;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        // The format of sha256sum: 64 hexadecimal digits, two spaces and the file name.
        const hex_len = Sha256.digest_length * 2;
        if (line.len < hex_len + 2 or !std.mem.eql(u8, line[hex_len..][0..2], "  ")) return error.InvalidSums;
        const file_name = line[hex_len + 2 ..];
        if (!std.mem.endsWith(u8, file_name, ".db")) return error.InvalidSums;
        var fixture: Fixture = .{ .name = file_name[0 .. file_name.len - ".db".len], .sha256 = undefined };
        _ = try std.fmt.hexToBytes(&fixture.sha256, line[0..hex_len]);
        try fixtures.append(arena, fixture);
    }
    try testing.expect(fixtures.items.len > 0);
    return fixtures.items;
}

test "fixtures: every database matches its recorded SHA-256" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (try listFixtures(arena)) |fixture| {
        var actual: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(try fixture.read(arena, "db"), &actual, .{});
        errdefer std.debug.print("SHA-256 of {s}.db differs\n", .{fixture.name});
        try testing.expectEqualSlices(u8, &fixture.sha256, &actual);
    }
}

test "fixtures: every file belongs to a recorded database and the total is small" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fixtures = try listFixtures(arena);
    var dir = try Io.Dir.cwd().openDir(testing.io, fixtures_path, .{ .iterate = true });
    defer dir.close(testing.io);
    var total: u64 = 0;
    var entries = dir.iterate();
    while (try entries.next(testing.io)) |entry| {
        total += (try dir.statFile(testing.io, entry.name, .{})).size;
        if (!isKnown(fixtures, entry.name)) {
            std.debug.print("unexpected file: {s}/{s}\n", .{ fixtures_path, entry.name });
            return error.UnexpectedFile;
        }
    }
    try testing.expect(total <= total_limit);
}

fn isKnown(fixtures: []const Fixture, file_name: []const u8) bool {
    for ([_][]const u8{ sums_name, ".gitattributes" }) |name| {
        if (std.mem.eql(u8, file_name, name)) return true;
    }
    for (fixtures) |fixture| {
        if (!std.mem.startsWith(u8, file_name, fixture.name)) continue;
        for ([_][]const u8{ ".db", ".sql", ".dump" }) |extension| {
            if (std.mem.eql(u8, file_name[fixture.name.len..], extension)) return true;
        }
    }
    return false;
}

test "fixtures: sqlite3 dumps a copy of every database as recorded" {
    try oracle.forEach(struct {
        fn run(space: Workspace, real: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            for (try listFixtures(arena)) |fixture| {
                try space.dir.writeFile(space.io, .{ .sub_path = "copy.db", .data = try fixture.read(arena, "db") });
                try expectRecordedDump(arena, space, real, "copy.db", fixture);
            }
        }
    }.run);
}

test "fixtures: the recorded SQL makes a database with the same dump" {
    try oracle.forEach(struct {
        fn run(space: Workspace, real: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            for (try listFixtures(arena)) |fixture| {
                const database = try std.fmt.allocPrint(arena, "{s}.db", .{fixture.name});
                try makeDatabase(space, real, database, try fixture.read(arena, "sql"));
                // The sqlite3 from Apple cannot reserve fewer than 12 bytes. Its pages split differently from a fixture made with 0,
                // and the root page numbers do not match, so only check that the file is sound.
                const made = try space.dir.readFileAlloc(space.io, database, arena, .limited(total_limit));
                const recorded = try fixture.read(arena, "db");
                if (made[20] == 12 and recorded[20] == 0) {
                    var log: Io.Writer.Allocating = .init(arena);
                    errdefer std.debug.print("{s}: {s}\n", .{ fixture.name, log.written() });
                    try dump.checkIntegrity(arena, space, real, database, &log.writer);
                    continue;
                }
                try expectRecordedDump(arena, space, real, database, fixture);
            }
        }
    }.run);
}

/// Runs `sql` to make a new `database`.
fn makeDatabase(space: Workspace, sqlite3: oracle.Sqlite3, database: []const u8, sql: []const u8) !void {
    try space.dir.writeFile(space.io, .{ .sub_path = "make.sql", .data = sql });
    const result = try sqlite3.run(space, database, &.{".read make.sql"}, .{});
    defer result.deinit(space.gpa);
    if (!result.term.success()) {
        std.debug.print("cannot make {s}: {s}\n", .{ database, result.stderr });
        return error.CannotCreateDatabase;
    }
}

test "fixtures: the recorded SQL makes a database with the same layout" {
    try oracle.forEach(struct {
        fn run(space: Workspace, real: oracle.Sqlite3) !void {
            _ = try expectRecordedLayouts(space, real);
        }
    }.run);
}

test "fixtures: the recorded SQL makes the same layout when sqlite3 reserves at least 12 bytes" {
    try oracle.forEach(struct {
        fn run(space: Workspace, real: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const reserving = try fake_sqlite3.createReserving12(arena_state.allocator(), space, real);
            try testing.expectEqual(12, try expectRecordedLayouts(space, reserving));
        }
    }.run);
}

/// Checks for every `.sql` here that it makes the same layout as the fixture. Returns the answer of `minimumReserve`.
fn expectRecordedLayouts(space: Workspace, sqlite3: oracle.Sqlite3) !u8 {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const minimum = try minimumReserve(arena, space, sqlite3);
    for (try listFixtures(arena)) |fixture| {
        var log: Io.Writer.Allocating = .init(arena);
        errdefer std.debug.print("{s}: {s}", .{ fixture.name, log.written() });
        const database = try std.fmt.allocPrint(arena, "{s}.db", .{fixture.name});
        try checkLayout(arena, space, sqlite3, minimum, fixture, database, try fixture.read(arena, "sql"), &log.writer);
    }
    return minimum;
}

test "fixtures: changing the page size or the reserved bytes in the SQL is noticed" {
    try oracle.forEach(struct {
        fn run(space: Workspace, real: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const minimum = try minimumReserve(arena, space, real);
            for (try listFixtures(arena)) |fixture| {
                errdefer std.debug.print("{s}\n", .{fixture.name});
                const sql = try fixture.read(arena, "sql");
                const recorded = try readLayout(arena, try fixture.read(arena, "db"));

                // A size that no fixture uses.
                const setting = try std.fmt.allocPrint(arena, "PRAGMA page_size = {d};", .{recorded.page_size});
                try testing.expectEqual(1, std.mem.count(u8, sql, setting));
                const resized = try std.mem.replaceOwned(u8, arena, sql, setting, "PRAGMA page_size = 8192;");
                try expectNoticed(arena, space, real, minimum, fixture, resized, "page size: ");

                // Once set, the reserve cannot be made smaller by later lines, so adding this at the top is enough.
                for ([_]u8{ 12, 32 }) |reserve| {
                    // With this sqlite3, the change would give the same file.
                    if (reserve == @max(recorded.reserve, minimum)) continue;
                    const reserved = try std.fmt.allocPrint(arena, ".filectrl reserve_bytes {d}\n{s}", .{ reserve, sql });
                    try expectNoticed(arena, space, real, minimum, fixture, reserved, "reserved bytes: ");
                }
            }
        }
    }.run);
}

/// Checks that `sql` makes a layout different from `fixture`, and that `part` is reported as the first difference.
fn expectNoticed(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, minimum: u8, fixture: Fixture, sql: []const u8, part: []const u8) !void {
    var log: Io.Writer.Allocating = .init(arena);
    try testing.expectError(error.LayoutDiffers, checkLayout(arena, space, sqlite3, minimum, fixture, "changed.db", sql, &log.writer));
    try testing.expectStringStartsWith(log.written(), part);
    try space.dir.deleteFile(space.io, "changed.db");
}

/// Runs `sql` to make `database`, and checks that its layout is the same as the `.db` of `fixture`. Writes any difference to `log`.
/// `minimum` is the answer of `minimumReserve`.
fn checkLayout(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, minimum: u8, fixture: Fixture, database: []const u8, sql: []const u8, log: *Io.Writer) !void {
    try makeDatabase(space, sqlite3, database, sql);
    const made = try readLayout(arena, try space.dir.readFileAlloc(space.io, database, arena, .limited(total_limit)));
    const recorded = try readLayout(arena, try fixture.read(arena, "db"));

    if (made.page_size != recorded.page_size) {
        try log.print("page size: recorded {d}, made {d}\n", .{ recorded.page_size, made.page_size });
        return error.LayoutDiffers;
    }
    // The reserve may differ from the fixture only when this sqlite3 cannot go that low. Judging by the value in the new file alone would miss a change in the `.sql`.
    const reserve = @max(recorded.reserve, minimum);
    if (made.reserve != reserve) {
        try log.print("reserved bytes: expected {d}, made {d}\n", .{ reserve, made.reserve });
        return error.LayoutDiffers;
    }
    // With a different reserve, a trunk page holds a different number of entries, so compare only the number of trunk pages.
    const same = if (made.reserve == recorded.reserve)
        std.mem.eql(u32, recorded.trunks, made.trunks)
    else
        recorded.trunks.len == made.trunks.len;
    if (!same) {
        try log.print("free pages in each trunk: recorded {any}, made {any}\n", .{ recorded.trunks, made.trunks });
        return error.LayoutDiffers;
    }
}

/// The fewest reserved bytes that this sqlite3 can go down to: 0 in ordinary versions, 12 in the one from Apple.
fn minimumReserve(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3) !u8 {
    try makeDatabase(space, sqlite3, "minimum.db", ".filectrl reserve_bytes 0\nCREATE TABLE t(x);\n");
    return (try readLayout(arena, try space.dir.readFileAlloc(space.io, "minimum.db", arena, .limited(total_limit)))).reserve;
}

/// Checks that `database` is sound and that its dump is the same as the `.dump` of `fixture`.
fn expectRecordedDump(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, database: []const u8, fixture: Fixture) !void {
    var log: Io.Writer.Allocating = .init(arena);
    errdefer std.debug.print("{s}: {s}\n", .{ fixture.name, log.written() });
    try dump.checkIntegrity(arena, space, sqlite3, database, &log.writer);
    const actual = try dump.dumpDatabase(arena, space, sqlite3, database, &log.writer);
    // If they differ, this lets you see it in the temporary folder that is kept.
    try space.dir.writeFile(space.io, .{ .sub_path = try std.fmt.allocPrint(arena, "{s}.dump", .{fixture.name}), .data = actual });
    try dump.compare(try fixture.read(arena, "dump"), actual, &log.writer);
}

test "fixtures: every shape is in at least one database" {
    try oracle.forEach(struct {
        fn run(space: Workspace, real: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var found: std.EnumSet(Shape) = .empty;
            for (try listFixtures(arena)) |fixture| {
                errdefer std.debug.print("cannot read the shapes of {s}.db\n", .{fixture.name});
                const bytes = try fixture.read(arena, "db");
                found.setUnion(try headerShapes(arena, bytes));

                var log: Io.Writer.Allocating = .init(arena);
                errdefer std.debug.print("{s}", .{log.written()});
                try space.dir.writeFile(space.io, .{ .sub_path = "copy.db", .data = bytes });
                const sql = "SELECT count(*) > 0 FROM pragma_table_list WHERE schema = 'main' AND wr;";
                const output = try dump.query(arena, space, real, "copy.db", sql, &log.writer);
                if (std.mem.eql(u8, output, "1\n")) found.insert(.without_rowid);
            }
            var missing = found.complement().iterator();
            var failed = false;
            while (missing.next()) |shape| {
                std.debug.print("no fixture has the shape {t}\n", .{shape});
                failed = true;
            }
            if (failed) return error.MissingShape;
        }
    }.run);
}

/// The parts of the file layout that do not show in the contents of the tables.
const Layout = struct {
    page_size: usize,
    reserve: u8,
    /// For each trunk page, in the order of the freelist, how many free pages it lists.
    trunks: []const u32,
};

/// Reads the layout from the bytes of the file, without relying on sqlite3.
fn readLayout(arena: Allocator, bytes: []const u8) !Layout {
    if (bytes.len < 512 or !std.mem.startsWith(u8, bytes, "SQLite format 3\x00")) return error.InvalidDatabase;
    const page_size: usize = switch (std.mem.readInt(u16, bytes[16..18], .big)) {
        1 => 65536,
        else => |size| size,
    };
    if (page_size < 512 or bytes.len % page_size != 0) return error.InvalidDatabase;

    const page_count = bytes.len / page_size;
    var trunks: std.ArrayList(u32) = .empty;
    var next = std.mem.readInt(u32, bytes[32..36], .big);
    while (next != 0) {
        // Stop at the number of pages, so that this ends even if the list is a loop.
        if (next > page_count or trunks.items.len >= page_count) return error.InvalidDatabase;
        const page = bytes[(next - 1) * page_size ..][0..page_size];
        try trunks.append(arena, std.mem.readInt(u32, page[4..8], .big));
        next = std.mem.readInt(u32, page[0..4], .big);
    }
    return .{ .page_size = page_size, .reserve = bytes[20], .trunks = trunks.items };
}

/// Returns the shapes that the bytes of the file show, without relying on sqlite3.
fn headerShapes(arena: Allocator, bytes: []const u8) !std.EnumSet(Shape) {
    const layout = try readLayout(arena, bytes);
    var shapes: std.EnumSet(Shape) = .empty;
    if (layout.page_size == 512) shapes.insert(.page_512);
    if (layout.page_size == 65536) shapes.insert(.page_65536);

    switch (layout.reserve) {
        0 => shapes.insert(.reserved_0),
        12 => shapes.insert(.reserved_12),
        else => {},
    }
    shapes.insert(switch (std.mem.readInt(u32, bytes[56..60], .big)) {
        1 => .utf_8,
        2 => .utf_16le,
        3 => .utf_16be,
        else => return error.InvalidDatabase,
    });
    // Offset 52 is the largest root page number, which is not 0 only with auto_vacuum. Offset 64 is the flag for INCREMENTAL.
    if (std.mem.readInt(u32, bytes[52..56], .big) != 0) {
        const incremental = std.mem.readInt(u32, bytes[64..68], .big) != 0;
        shapes.insert(if (incremental) .auto_vacuum_incremental else .auto_vacuum_full);
    }
    // On page 1, the header of the tree page comes after the 100 bytes of the file header. 5 is an interior page of a table.
    if (bytes[100] == 5) shapes.insert(.first_page_interior);

    if (layout.trunks.len >= 2) shapes.insert(.freelist_trunks);
    return shapes;
}
