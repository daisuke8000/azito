//! Tests of the databases in `test/interrupted`, which look as if writing stopped halfway.
//!
//! Each one is a set of `NAME.sql` (how to make it), `NAME.db`, its neighbor `NAME.db-journal` or `NAME.db-wal`, and `NAME.dump`.
//! `SHA256SUMS` records the hashes of the `.db` and the neighbor. The `.dump` has what sqlite3 finds when it opens the database with the neighbor,
//! which is the last committed contents. In the `.sql`, everything from the line `BEGIN;` on is never committed.
//!
//! Opening an original directly with sqlite3 would remove the neighbor, so sqlite3 always gets a copy in a temporary folder.
//!
//! To add one, run these commands in `test/interrupted` (sqlite3 ends with KILL because the `.sql` tells it to). If you then run `zig build test-oracle`
//! without the `.dump`, it leaves `NAME.dump` in the temporary folder that it keeps. Check its contents, then put it here.
//!
//!     sqlite3 -init /dev/null -batch -bail NAME.db ".read NAME.sql"
//!     rm -f *.db-shm
//!     sha256sum *.db *.db-* > SHA256SUMS

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;
const testing = std.testing;
const dump = @import("dump.zig");
const oracle = @import("sqlite3.zig");
const workspaces = @import("workspace.zig");
const Workspace = workspaces.Workspace;
const azito = @import("azito");

/// `zig build` runs the tests in the root of the repository.
const fixtures_path = "test/interrupted";
const sums_name = "SHA256SUMS";
const total_limit = 1_000_000;

/// Shapes that must each be in at least one fixture.
const Shape = enum {
    /// Needs a rollback.
    journal_hot,
    /// Stopped before the sync, so only the magic number and the record count are still 0.
    journal_zero_head,
    journal_garbage,
    /// `journal_mode = PERSIST` left it after a commit, with the first 28 bytes set to 0.
    journal_persist,
    /// `journal_mode = TRUNCATE` left it after a commit, with a length of 0.
    journal_truncate,
    wal_empty,
    wal_frames,

    /// Whether the neighbor makes sqlite3 change the `.db` when it opens it.
    fn changesDatabase(self: Shape) bool {
        return self == .journal_hot or self == .wal_frames;
    }
};

const Neighbor = enum {
    journal,
    wal,

    fn suffix(self: Neighbor) []const u8 {
        return switch (self) {
            .journal => ".db-journal",
            .wal => ".db-wal",
        };
    }
};

const Fixture = struct {
    /// The name without an extension.
    name: []const u8,
    neighbor: Neighbor,

    fn read(self: Fixture, arena: Allocator, suffix: []const u8) ![]const u8 {
        return readFile(arena, try self.fileName(arena, suffix));
    }

    fn fileName(self: Fixture, arena: Allocator, suffix: []const u8) ![]const u8 {
        return std.mem.concat(arena, u8, &.{ self.name, suffix });
    }

    fn shape(self: Fixture, arena: Allocator) !Shape {
        return shapeOf(try self.read(arena, ".db"), self.neighbor, try self.read(arena, self.neighbor.suffix()));
    }
};

const Sum = struct { file_name: []const u8, sha256: [Sha256.digest_length]u8 };

fn readFile(arena: Allocator, file_name: []const u8) ![]const u8 {
    const path = try std.fs.path.join(arena, &.{ fixtures_path, file_name });
    return Io.Dir.cwd().readFileAlloc(testing.io, path, arena, .limited(total_limit)) catch |err| {
        std.debug.print("cannot read {s}: {t}\n", .{ path, err });
        return err;
    };
}

/// Returns every line of the recorded sums.
fn listSums(arena: Allocator) ![]const Sum {
    var sums: std.ArrayList(Sum) = .empty;
    var lines = std.mem.tokenizeScalar(u8, try readFile(arena, sums_name), '\n');
    while (lines.next()) |line| {
        // The format of sha256sum: 64 hexadecimal digits, two spaces and the file name.
        const hex_len = Sha256.digest_length * 2;
        if (line.len < hex_len + 2 or !std.mem.eql(u8, line[hex_len..][0..2], "  ")) return error.InvalidSums;
        var sum: Sum = .{ .file_name = line[hex_len + 2 ..], .sha256 = undefined };
        _ = try std.fmt.hexToBytes(&sum.sha256, line[0..hex_len]);
        try sums.append(arena, sum);
    }
    return sums.items;
}

/// Returns every recorded `.db` together with its neighbor. There must be exactly one neighbor.
fn listFixtures(arena: Allocator) ![]const Fixture {
    const sums = try listSums(arena);
    var fixtures: std.ArrayList(Fixture) = .empty;
    for (sums) |sum| {
        if (!std.mem.endsWith(u8, sum.file_name, ".db")) continue;
        const name = sum.file_name[0 .. sum.file_name.len - ".db".len];
        var found: ?Neighbor = null;
        for (std.enums.values(Neighbor)) |neighbor| {
            const fixture: Fixture = .{ .name = name, .neighbor = neighbor };
            if (!hasSum(sums, try fixture.fileName(arena, neighbor.suffix()))) continue;
            if (found != null) return error.InvalidSums;
            found = neighbor;
        }
        try fixtures.append(arena, .{ .name = name, .neighbor = found orelse return error.InvalidSums });
    }
    // The numbers do not match if there is a neighbor without its `.db`, or a line with any other name.
    if (fixtures.items.len == 0 or sums.len != fixtures.items.len * 2) return error.InvalidSums;
    return fixtures.items;
}

fn hasSum(sums: []const Sum, file_name: []const u8) bool {
    for (sums) |sum| {
        if (std.mem.eql(u8, sum.file_name, file_name)) return true;
    }
    return false;
}

test "interrupted: every database and its neighbor match their recorded SHA-256" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    _ = try listFixtures(arena); // This also checks that no set has only one of its two files recorded.
    for (try listSums(arena)) |sum| {
        var actual: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(try readFile(arena, sum.file_name), &actual, .{});
        errdefer std.debug.print("SHA-256 of {s} differs\n", .{sum.file_name});
        try testing.expectEqualSlices(u8, &sum.sha256, &actual);
    }
}

test "interrupted: every file belongs to a recorded database and the total is small" {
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
        for ([_][]const u8{ ".db", fixture.neighbor.suffix(), ".sql", ".dump" }) |suffix| {
            if (std.mem.eql(u8, file_name[fixture.name.len..], suffix)) return true;
        }
    }
    return false;
}

test "interrupted: every shape is in at least one database" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var found: std.EnumSet(Shape) = .empty;
    for (try listFixtures(arena)) |fixture| {
        errdefer std.debug.print("cannot read the shape of {s}.db\n", .{fixture.name});
        found.insert(try fixture.shape(arena));
    }
    var missing = found.complement().iterator();
    var failed = false;
    while (missing.next()) |shape| {
        std.debug.print("no fixture has the shape {t}\n", .{shape});
        failed = true;
    }
    if (failed) return error.MissingShape;
}

/// Returns the shape that the bytes of the files show, without relying on sqlite3. It is an error if they show none of them.
fn shapeOf(database: []const u8, neighbor: Neighbor, bytes: []const u8) !Shape {
    if (database.len < 512 or !std.mem.startsWith(u8, database, "SQLite format 3\x00")) return error.InvalidDatabase;
    // Offsets 18 and 19 are the versions for writing and reading. 2 marks WAL.
    const version: u8 = switch (neighbor) {
        .journal => 1,
        .wal => 2,
    };
    if (database[18] != version or database[19] != version) return error.InvalidDatabase;

    switch (neighbor) {
        .journal => {
            const magic = "\xd9\xd5\x05\xf9\x20\xa1\x63\xd7";
            if (bytes.len == 0) return .journal_truncate;
            if (bytes.len < 512) return error.UnknownShape;
            if (std.mem.startsWith(u8, bytes, magic)) {
                // With no records, there is nothing to roll back.
                return if (std.mem.readInt(u32, bytes[8..12], .big) > 0) .journal_hot else error.UnknownShape;
            }
            if (bytes[0] != 0) return .journal_garbage;
            // The header has 8 bytes of magic number and 4 bytes of record count, then a random number, the original page count, the sector size and the page size.
            if (std.mem.allEqual(u8, bytes, 0)) return error.UnknownShape;
            if (std.mem.allEqual(u8, bytes[0..28], 0)) return .journal_persist;
            if (std.mem.allEqual(u8, bytes[0..12], 0)) return .journal_zero_head;
            return error.UnknownShape;
        },
        .wal => {
            if (bytes.len == 0) return .wal_empty;
            // The header has 32 bytes. After it come frames, each one a 24-byte header and a page.
            if (bytes.len < 32) return error.UnknownShape;
            if (std.mem.readInt(u32, bytes[0..4], .big) & ~@as(u32, 1) != 0x377f0682) return error.UnknownShape;
            const page_size = std.mem.readInt(u32, bytes[8..12], .big);
            if (page_size < 512 or page_size > 65536) return error.UnknownShape;
            return if (bytes.len >= 32 + 24 + page_size) .wal_frames else error.UnknownShape;
        },
    }
}

test "interrupted: sqlite3 brings a copy of every database back to the last commit" {
    try oracle.forEach(struct {
        fn run(space: Workspace, real: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            for (try listFixtures(arena)) |fixture| {
                const recorded = try fixture.read(arena, ".db");
                const database = try fixture.fileName(arena, ".db");
                const neighbor = try fixture.fileName(arena, fixture.neighbor.suffix());
                try space.dir.writeFile(space.io, .{ .sub_path = database, .data = recorded });
                try space.dir.writeFile(space.io, .{ .sub_path = neighbor, .data = try fixture.read(arena, fixture.neighbor.suffix()) });
                try expectRecordedDump(arena, space, real, database, fixture);

                // In the shapes that need the neighbor the `.db` changes, and in the others not a single byte does.
                errdefer std.debug.print("{s}: unexpected change of the database, or none\n", .{fixture.name});
                const opened = try space.dir.readFileAlloc(space.io, database, arena, .limited(total_limit));
                const shape = try fixture.shape(arena);
                try testing.expectEqual(shape.changesDatabase(), !std.mem.eql(u8, recorded, opened));
                // The journal is gone once the rollback is done.
                if (shape == .journal_hot) try testing.expectError(error.FileNotFound, space.dir.access(space.io, neighbor, .{}));
            }
        }
    }.run);
}

test "interrupted: the recorded SQL leaves the same shape and the same last commit" {
    try oracle.forEach(struct {
        fn run(space: Workspace, real: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            for (try listFixtures(arena)) |fixture| {
                errdefer std.debug.print("{s}: the recorded SQL gives another result\n", .{fixture.name});
                const sql = try fixture.read(arena, ".sql");
                // Running only what comes before `BEGIN;` gives the contents before the write, without relying on a rollback.
                const committed = sql[0 .. std.mem.find(u8, sql, "\nBEGIN;\n") orelse sql.len];
                try make(space, real, "before.db", committed);
                try expectRecordedDump(arena, space, real, "before.db", fixture);
                try space.dir.deleteFile(space.io, "before.db");

                const database = try fixture.fileName(arena, ".db");
                try make(space, real, database, sql);
                const made = try space.dir.readFileAlloc(space.io, database, arena, .limited(total_limit));
                const neighbor = try space.dir.readFileAlloc(space.io, try fixture.fileName(arena, fixture.neighbor.suffix()), arena, .limited(total_limit));
                const made_shape = try shapeOf(made, fixture.neighbor, neighbor);
                // The sqlite3 from Apple (which reserves 12 bytes) does not spill pages before the commit even with a small cache_spill,
                // so it stops while the journal header is still 0. The last committed contents are checked below in the same way.
                const apple_does_not_spill = made[20] == 12 and made_shape == .journal_zero_head;
                const recorded_shape = try fixture.shape(arena);
                if (!(recorded_shape == .journal_hot and apple_does_not_spill)) try testing.expectEqual(recorded_shape, made_shape);
                try expectRecordedDump(arena, space, real, database, fixture);
            }
        }
    }.run);
}

/// Makes `database` with `sql`. If `sql` stops its own sqlite3 with KILL, also checks that it ended that way.
fn make(space: Workspace, sqlite3: oracle.Sqlite3, database: []const u8, sql: []const u8) !void {
    try space.dir.writeFile(space.io, .{ .sub_path = "make.sql", .data = sql });
    const result = try sqlite3.run(space, database, &.{".read make.sql"}, .{});
    defer result.deinit(space.gpa);
    errdefer std.debug.print("cannot make {s}: {f}: {s}\n", .{ database, result.term, result.stderr });
    const kills = std.mem.find(u8, sql, "\n.system kill -9 $PPID\n") != null;
    const expected: std.process.Child.Term = if (kills) .{ .signal = .KILL } else .{ .exited = 0 };
    try testing.expectEqual(expected, result.term);
}

/// Checks that `database` is sound and that its dump is the same as the `.dump` of `fixture`.
fn expectRecordedDump(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, database: []const u8, fixture: Fixture) !void {
    var log: Io.Writer.Allocating = .init(arena);
    errdefer std.debug.print("{s}: {s}\n", .{ fixture.name, log.written() });
    try dump.checkIntegrity(arena, space, sqlite3, database, &log.writer);
    const actual = try dump.dumpDatabase(arena, space, sqlite3, database, &log.writer);
    // If they differ, this lets you see it in the temporary folder that is kept.
    try space.dir.writeFile(space.io, .{ .sub_path = try fixture.fileName(arena, ".dump"), .data = actual });
    try dump.compare(try fixture.read(arena, ".dump"), actual, &log.writer);
}

/// The error with which azito refuses the shape, or null for a shape that it can read.
fn refusal(shape: Shape) ?anyerror {
    return switch (shape) {
        // sqlite3 would ignore the garbage and read the database, but azito does not look into the contents, so it refuses.
        .journal_hot, .journal_garbage => error.HotJournal,
        .wal_frames => error.WalMode,
        .journal_zero_head, .journal_persist, .journal_truncate, .wal_empty => null,
    };
}

test "interrupted: azito refuses what needs the neighbor and reads the last commit from the rest" {
    try workspaces.run(testing.allocator, testing.io, struct {
        fn run(space: Workspace) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            for (try listFixtures(arena)) |fixture| {
                errdefer std.debug.print("{s}: azito gives another result\n", .{fixture.name});
                const names = [_][]const u8{ ".db", fixture.neighbor.suffix() };
                for (names) |suffix| {
                    try space.dir.writeFile(space.io, .{ .sub_path = try fixture.fileName(arena, suffix), .data = try fixture.read(arena, suffix) });
                }
                try expectResult(arena, space, fixture);
                // Whether azito refuses or reads, it changes neither file.
                for (names) |suffix| {
                    const after = try space.dir.readFileAlloc(space.io, try fixture.fileName(arena, suffix), arena, .limited(total_limit));
                    try testing.expectEqualSlices(u8, try fixture.read(arena, suffix), after);
                }
            }
        }
    }.run, .{});
}

/// Checks that a copy in the temporary folder is opened or refused as expected, and that the check gives the same answer.
fn expectResult(arena: Allocator, space: Workspace, fixture: Fixture) !void {
    var clock: azito.ManualClock = .{};
    var prng: std.Random.DefaultPrng = .init(0);
    const files: azito.OsStorage = .init(space.gpa, space.io, space.dir, try fixture.fileName(arena, ".db"), clock.clock(), prng.random());
    const file = try files.openReadOnly();
    defer file.close();
    if (refusal(try fixture.shape(arena))) |expected| {
        try testing.expectError(expected, azito.Database.open(space.gpa, file, .{}));
        var report: azito.read_start.Report = .{};
        try testing.expectError(expected, azito.check.check(space.gpa, file, &report));
        return;
    }
    var report: azito.read_start.Report = .{};
    const problems = try azito.check.check(space.gpa, file, &report);
    defer space.gpa.free(problems);
    try testing.expectEqual(0, problems.len);

    const db: *azito.Database = try .open(space.gpa, file, .{});
    defer db.close();
    try testing.expect(!db.mayRaceWithWal());
    var actual: Io.Writer.Allocating = .init(arena);
    try writeDump(&actual.writer, db);
    var log: Io.Writer.Allocating = .init(arena);
    errdefer std.debug.print("{s}\n", .{log.written()});
    try dump.compare(try fixture.read(arena, ".dump"), actual.written(), &log.writer);
}

/// Writes the same form as `dump.dumpDatabase`. Works only when, as in these fixtures, there is one table and the rowids of `sqlite_schema` run from 1 without gaps.
fn writeDump(writer: *Io.Writer, db: *azito.Database) !void {
    const entries = try db.entries();
    try writer.writeAll("table \"sqlite_schema\"\n");
    for (entries, 1..) |entry, rowid| {
        try writer.print("{d}|text:{X}|text:{X}|text:{X}|integer:{d}|text:{X}\n", .{
            rowid, @tagName(entry.object), entry.name, entry.table_name, entry.root_page, entry.sql.?,
        });
    }
    for (entries) |entry| {
        if (entry.object != .table) continue;
        try writer.print("table \"{s}\"\n", .{entry.name});
        var cursor = try (try db.table(entry.name)).cursor();
        defer cursor.deinit();
        var found = try cursor.first();
        while (found) : (found = try cursor.next()) {
            try writer.print("{d}", .{cursor.rowid().?});
            for (try cursor.readRow()) |value| switch (value) {
                .null => try writer.writeAll("|null"),
                .integer => |integer| try writer.print("|integer:{d}", .{integer}),
                .real => |real| try writer.print("|real:{X:0>16}", .{@as(u64, @bitCast(real))}),
                .text => |text| try writer.print("|text:{X}", .{text.bytes}),
                .blob => |bytes| try writer.print("|blob:{X}", .{bytes}),
            };
            try writer.writeByte('\n');
        }
    }
}
