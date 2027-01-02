//! Tests with damaged fixtures, with broken and very large statements, and with injected failures. In all cases azito must not crash, must end within a
//! fixed number of steps or with limited memory, and must leave nothing borrowed.
//!
//! The damage depends only on the name of the fixture and the round number, or on a seed, so it is always the same.
//! The number of damaged copies per fixture, and of broken statements, is small by default. Raise it with, for example, `zig build test-crash -Ddamage-rounds=1000`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;
const azito = @import("azito");
const cli = @import("cli");
const options = @import("options");
const fixtures_tests = @import("oracle/fixtures_tests.zig");
const oracle = @import("oracle/sqlite3.zig");
const query_gen = @import("oracle/query_gen.zig");
const query_tests = @import("oracle/query_tests.zig");
const workspace = @import("oracle/workspace.zig");
const Workspace = workspace.Workspace;
const FaultStorage = azito.FaultStorage;
const Storage = azito.Storage;

const min_page_size = 512;
/// The maximum depth of a tree, plus one overflow page. With a small cache, reading the same page again shows up in the number of reads.
const cache_pages = azito.cursor.max_depth + 1;

/// What to try on a file.
const Work = enum {
    /// Open the file, and read every row of each readable table from the front and from the back.
    read,
    check,
    /// Open the file, and run statements on each readable table.
    query,
};

/// The most steps that one action may take. It depends on the file size, not on how the file is damaged.
/// An action is opening, walking from one end to the other, seeking a rowid, or checking.
const Limits = struct {
    /// Reads from `Storage`.
    reads: u64,
    /// Rows moved over.
    rows: u64,

    fn init(work: Work, file_size: usize) Limits {
        // There are never more pages than this, even if a damaged header changes the page size.
        const pages = std.math.divCeil(u64, file_size, min_page_size) catch unreachable;
        const rounded_size = pages * min_page_size;
        return .{
            .reads = switch (work) {
                // A walk visits no more leaves than there are pages, and borrows at most 20 pages for each.
                // All overflowing payloads together are no larger than the file, and each is longer than 90 bytes, so the remaining 10 are enough for them.
                .read => 30 * pages + 1,
                // Every page is read at most twice, and the pointer map once for each page number found.
                // A 2-byte cell pointer gives at most two page numbers, so all of this together is no more than the number of bytes in the file.
                .check => rounded_size + 1,
                // A statement reads the header, and maybe the list of tables again. Then it walks to the end once, and reads the
                // overflow pages of a row once for the conditions or the ORDER BY, and once more for the columns. With a GROUP BY, that is
                // once each for its terms, the functions, and the columns.
                .query => 40 * pages + 2,
            },
            // Each row uses 2 bytes for its cell pointer, and a walk visits no more leaves than there are pages.
            .rows = rounded_size,
        };
    }
};

/// The steps of one run.
const Steps = struct {
    limits: Limits,
    /// If set, reads start to fail once an action goes over its limit of reads.
    guard: ?*FaultStorage = null,
    /// How many rows were read.
    rows: u64 = 0,
    /// How many problems the check found.
    problems: usize = 0,
    /// How many times azito answered that something is corrupt or unsupported.
    refusals: u64 = 0,

    /// Starts counting reads again for the next action.
    fn begin(self: *Steps) void {
        if (self.guard) |guard| guard.fault.n = guard.count + self.limits.reads + 1;
    }
};

/// Injected failures and failures of the test itself. Errors that say the file is damaged are not in here.
const WorkError = error{ InputOutput, OutOfMemory, TooManyRows, UnexpectedError, WrongProblem };

fn perform(work: Work, gpa: Allocator, file: Storage, steps: *Steps) WorkError!void {
    return switch (work) {
        .read => readTables(gpa, file, steps),
        .check => checkFile(gpa, file, steps),
        .query => queryTables(gpa, file, steps),
    };
}

/// Counts an error that a damaged file is allowed to give, and returns any other as it is.
fn refuse(steps: *Steps, err: anyerror) WorkError!void {
    switch (err) {
        error.NotADatabase, error.Corrupt, error.Unsupported, error.NoSuchTable => steps.refusals += 1,
        error.InputOutput => return error.InputOutput,
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            std.debug.print("unexpected error: {t}\n", .{err});
            return error.UnexpectedError;
        },
    }
}

fn readTables(gpa: Allocator, file: Storage, steps: *Steps) WorkError!void {
    steps.begin();
    const db = azito.Database.open(gpa, file, .{ .cache_pages = cache_pages }) catch |err| return refuse(steps, err);
    defer db.close();
    for (db.entries() catch |err| return refuse(steps, err)) |entry| {
        if (entry.object != .table) continue;
        const table = db.table(entry.name) catch |err| {
            try refuse(steps, err);
            continue;
        };
        var cursor = table.cursor() catch |err| return refuse(steps, err);
        defer cursor.deinit();
        try walk(gpa, &cursor, .forward, steps);
        if (table.definition.without_rowid) continue;
        try walk(gpa, &cursor, .backward, steps);
        for ([_]i64{ std.math.minInt(i64), 0, 7, 300, std.math.maxInt(i64) }) |rowid| {
            steps.begin();
            _ = cursor.seek(rowid) catch |err| try refuse(steps, err);
        }
    }
}

/// Walks from one end to the other. Skips rows that cannot be read, and ends when the cursor cannot move.
fn walk(gpa: Allocator, cursor: *azito.database.Cursor, direction: enum { forward, backward }, steps: *Steps) WorkError!void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var rows: u64 = 0;
    steps.begin();
    while (true) : (rows += 1) {
        const moved = switch (direction) {
            .forward => if (rows == 0) cursor.first() else cursor.next(),
            .backward => if (rows == 0) cursor.last() else cursor.previous(),
        };
        if (!(moved catch |err| return refuse(steps, err))) return;
        if (rows == steps.limits.rows) return error.TooManyRows;
        const values = cursor.readRow() catch |err| {
            try refuse(steps, err);
            continue;
        };
        steps.rows += 1;
        _ = arena.reset(.{ .retain_with_limit = 64 * 1024 }); // Usable even if it could not keep the memory.
        for (values) |value| switch (value) {
            .text => |text| _ = try text.toUtf8(arena.allocator()),
            .real => |real| _ = try azito.real_text.format(arena.allocator(), real),
            .null, .integer, .blob => {},
        };
    }
}

fn queryTables(gpa: Allocator, file: Storage, steps: *Steps) WorkError!void {
    steps.begin();
    const db = azito.Database.open(gpa, file, .{ .cache_pages = cache_pages }) catch |err| return refuse(steps, err);
    defer db.close();
    for (db.entries() catch |err| return refuse(steps, err)) |entry| {
        if (entry.object != .table) continue;
        const table = db.table(entry.name) catch |err| {
            try refuse(steps, err);
            continue;
        };
        // To reach the last column, the content before it has to be passed.
        const columns = table.columns();
        for ([_][]const u8{
            "SELECT * FROM \"{t}\"",
            "SELECT 1 FROM \"{t}\"",
            "SELECT \"{a}\" || 'x', length(\"{z}\") FROM \"{t}\" WHERE \"{z}\" IS NOT NULL AND \"{a}\" <> 7",
            "SELECT \"{z}\" FROM \"{t}\" ORDER BY length(\"{z}\"), \"{a}\" DESC LIMIT 5",
            "SELECT DISTINCT \"{z}\", \"{a}\" FROM \"{t}\"",
            "SELECT \"{a}\", max(\"{z}\"), count(DISTINCT \"{a}\"), sum(\"{z}\") FROM \"{t}\"",
            // Only a few groups, because a test tries every single allocation.
            "SELECT \"{a}\", max(\"{z}\"), count(*) FROM \"{t}\" GROUP BY typeof(\"{z}\") HAVING count(*) > 0 ORDER BY \"{a}\"",
            "SELECT \"{z}\", count(\"{a}\") FROM \"{t}\" GROUP BY rowid LIMIT 3",
            "SELECT \"{z}\", max(rowid) FROM \"{t}\"",
            "SELECT \"{z}\" FROM \"{t}\" WHERE rowid IN (1, 7, 40) OR rowid > 300",
            "SELECT rowid FROM \"{t}\" WHERE rowid BETWEEN 2 AND 300 ORDER BY rowid DESC",
            "SELECT x.\"{z}\", y.\"{a}\" FROM \"{t}\" x JOIN \"{t}\" y ON x.\"{a}\" IS NOT y.\"{z}\" LIMIT 5",
            "SELECT x.\"{a}\", y.\"{z}\" FROM \"{t}\" x LEFT JOIN \"{t}\" y ON y.rowid = x.rowid + 1 LIMIT 5",
            // Where no index has the column with this collation, the rows of the second table are kept.
            "SELECT x.\"{a}\", y.* FROM \"{t}\" x LEFT JOIN \"{t}\" y ON y.\"{z}\" COLLATE rtrim = x.\"{z}\" LIMIT 5",
        }) |form| {
            if (table.definition.without_rowid and std.mem.find(u8, form, "rowid") != null) continue;
            var sql: []const u8 = try gpa.dupe(u8, form);
            defer gpa.free(sql);
            for ([_][]const u8{ "{t}", "{a}", "{z}" }, [_][]const u8{ entry.name, columns[0].name, columns[columns.len - 1].name }) |mark, name| {
                const replaced = try std.mem.replaceOwned(u8, gpa, sql, mark, name);
                gpa.free(sql);
                sql = replaced;
            }
            steps.begin();
            // Damaged names can be anything, so any refusal of the text is fine.
            var rows = db.query(sql) catch |err| switch (err) {
                error.OutOfMemory, error.InputOutput => |e| return e,
                else => {
                    // Text in UTF-16 is refused in a sound file too.
                    const encoding = if (db.contents) |contents| contents.header.text_encoding orelse .utf8 else .utf8;
                    if (encoding == .utf8) steps.refusals += 1;
                    continue;
                },
            };
            defer rows.deinit();
            try countRows(&rows, steps);
        }
        if (!table.definition.without_rowid) try runPrepared(gpa, db, entry.name, steps);
        for (entry.indexes) |index| if (index.is_usable) {
            const column = columns[index.key[0].source.column].name;
            try runIndexed("SELECT * FROM \"{s}\" WHERE \"{s}\" IN (?1, 7, 'bob') AND \"{s}\" IS ?1", gpa, db, entry.name, column, steps);
            try runIndexed("SELECT * FROM \"{s}\" WHERE \"{s}\" >= coalesce(?1, 7) AND \"{s}\" < x'00'", gpa, db, entry.name, column, steps);
            // The index has all that is needed.
            try runIndexed("SELECT \"{1s}\" FROM \"{0s}\" WHERE \"{2s}\" >= coalesce(?1, 7)", gpa, db, entry.name, column, steps);
            // The index gives the rows in order, from both ends.
            try runIndexed("SELECT *, ?1 FROM \"{s}\" WHERE \"{s}\" IS NOT 7 ORDER BY \"{s}\" DESC LIMIT 9 OFFSET 1", gpa, db, entry.name, column, steps);
            try runIndexed("SELECT \"{1s}\" FROM \"{0s}\" WHERE \"{2s}\" >= coalesce(?1, 7) ORDER BY 1 LIMIT 20", gpa, db, entry.name, column, steps);
            // The index is searched again for each row of another table.
            try runIndexed("SELECT y.*, ?1 FROM \"{s}\" x JOIN \"{0s}\" y ON y.\"{s}\" = x.\"{s}\" LIMIT 5", gpa, db, entry.name, column, steps);
            try runIndexed("SELECT x.*, ?1 FROM \"{s}\" x JOIN \"{0s}\" y ON x.\"{s}\" = +y.\"{s}\" LIMIT 5", gpa, db, entry.name, column, steps);
            try runIndexed("SELECT y.\"{1s}\", ?1 FROM \"{0s}\" x LEFT JOIN \"{0s}\" y ON y.\"{2s}\" IS x.\"{2s}\" LIMIT 5", gpa, db, entry.name, column, steps);
            try runIndexed("SELECT min(\"{1s}\"), * FROM \"{0s}\" WHERE \"{2s}\" IS NOT ?1", gpa, db, entry.name, column, steps);
        };
    }
}

/// Runs a statement whose variable is the value that the first row of `table` has in `column`, which is the first one of an index. `form` has a place for the
/// table, and two for the column.
fn runIndexed(comptime form: []const u8, gpa: Allocator, db: *azito.Database, table: []const u8, column: []const u8, steps: *Steps) WorkError!void {
    const first_sql = try std.fmt.allocPrint(gpa, "SELECT \"{s}\" FROM \"{s}\" LIMIT 1", .{ column, table });
    defer gpa.free(first_sql);
    const sql = try std.fmt.allocPrint(gpa, form, .{ table, column, column });
    defer gpa.free(sql);
    steps.begin();
    // The text of the statement was refused above too, if it cannot be read.
    const statement = db.prepare(sql) catch |err| switch (err) {
        error.OutOfMemory, error.InputOutput => |e| return e,
        else => return,
    };
    defer statement.deinit();
    {
        var rows = db.query(first_sql) catch |err| return refuse(steps, err);
        defer rows.deinit();
        const row = (rows.next() catch |err| return refuse(steps, err)) orelse return;
        statement.bind(1, row[0]) catch |err| return refuse(steps, err);
    }
    steps.begin();
    var rows = statement.query() catch |err| return refuse(steps, err);
    defer rows.deinit();
    try countRows(&rows, steps);
}

/// Runs one statement on `table`, which has rowids, with several values.
fn runPrepared(gpa: Allocator, db: *azito.Database, table: []const u8, steps: *Steps) WorkError!void {
    const sql = try std.fmt.allocPrint(gpa, "SELECT *, :low FROM \"{s}\" WHERE rowid >= :low LIMIT ?", .{table});
    defer gpa.free(sql);
    steps.begin();
    // The text of the statement was refused above too, if it cannot be read.
    const statement = db.prepare(sql) catch |err| switch (err) {
        error.OutOfMemory, error.InputOutput => |e| return e,
        else => return,
    };
    defer statement.deinit();
    for ([_]i64{ 1, 40, 300 }) |low| {
        statement.bindName(":low", .{ .integer = low }) catch |err| return refuse(steps, err);
        statement.bind(2, .{ .integer = 50 }) catch |err| return refuse(steps, err);
        steps.begin();
        var rows = statement.query() catch |err| {
            try refuse(steps, err);
            continue;
        };
        defer rows.deinit();
        try countRows(&rows, steps);
    }
}

fn countRows(rows: *azito.query.Rows, steps: *Steps) WorkError!void {
    var count: u64 = 0;
    while (rows.next() catch |err| last: {
        try refuse(steps, err);
        break :last null;
    }) |_| : (count += 1) {
        if (count == steps.limits.rows) return error.TooManyRows;
        steps.rows += 1;
    }
}

fn checkFile(gpa: Allocator, file: Storage, steps: *Steps) WorkError!void {
    steps.begin();
    var report: azito.read_start.Report = .{};
    const problems = azito.check.check(gpa, file, &report) catch |err| return refuse(steps, err);
    defer gpa.free(problems);
    const max_page = steps.limits.rows / min_page_size;
    for (problems) |problem| if (problem.page == 0 or problem.page > max_page) return error.WrongProblem;
    steps.problems = problems.len;
}

/// A file held in memory.
const Sample = struct {
    clock: azito.ManualClock,
    prng: std.Random.DefaultPrng,
    mem: azito.MemStorage,
    raw: Storage,
    size: usize,

    fn init(self: *Sample, bytes: []const u8) !void {
        self.clock = .{};
        self.prng = .init(0);
        self.mem = .init(testing.allocator, self.clock.clock(), self.prng.random());
        errdefer self.mem.deinit();
        self.raw = try self.mem.open();
        errdefer self.raw.close();
        try self.raw.writeAt(bytes, 0);
        self.size = bytes.len;
    }

    fn deinit(self: *Sample) void {
        self.raw.close();
        self.mem.deinit();
    }

    const Usage = struct {
        steps: Steps,
        reads: u64,
        allocations: usize,
        /// The total length of the allocations, including those already freed.
        allocated_bytes: usize,
    };

    /// Runs without injected failures. A read over the limit fails with `error.InputOutput`.
    fn measure(self: *Sample, work: Work) !Usage {
        // `Steps.begin` moves this to just past the limit.
        var fault: FaultStorage = .init(testing.allocator, .{ .n = 1, .options = .{ .op = .read, .mode = .persistent } });
        var steps: Steps = .{ .limits = .init(work, self.size), .guard = &fault };
        const file = try fault.wrap(try self.mem.open());
        defer file.close();
        var counting: testing.FailingAllocator = .init(testing.allocator, .{ .resize_fail_index = 0 });
        try perform(work, counting.allocator(), file, &steps);
        try testing.expectEqual(counting.allocated_bytes, counting.freed_bytes);
        return .{ .steps = steps, .reads = fault.count, .allocations = counting.alloc_index, .allocated_bytes = counting.allocated_bytes };
    }

    /// Makes only the `n`th read fail, counting from 1.
    fn expectReadFailure(self: *Sample, work: Work, n: u64) !void {
        errdefer std.debug.print("{t}: read {d} fails\n", .{ work, n });
        var steps: Steps = .{ .limits = .init(work, self.size) };
        var fault: FaultStorage = .init(testing.allocator, .{ .n = n, .options = .{ .op = .read } });
        const file = try fault.wrap(try self.mem.open());
        defer file.close();
        var counting: testing.FailingAllocator = .init(testing.allocator, .{});
        try testing.expectError(error.InputOutput, perform(work, counting.allocator(), file, &steps));
        try testing.expectEqual(1, fault.injected);
        try testing.expectEqual(counting.allocated_bytes, counting.freed_bytes);
    }

    /// Makes allocations fail from number `index` on, counting from 0. Returns true if that gives `error.OutOfMemory`.
    /// `ArenaAllocator.reset` can go on unchanged when it fails to merge the memory it keeps. In that case, checks that the result is the same as `expected` and returns false.
    fn failAllocation(self: *Sample, work: Work, index: usize, expected: Steps) !bool {
        errdefer std.debug.print("{t}: allocation {d} fails\n", .{ work, index });
        var steps: Steps = .{ .limits = .init(work, self.size) };
        var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = index, .resize_fail_index = 0 });
        const result = perform(work, failing.allocator(), self.raw, &steps);
        try testing.expect(failing.has_induced_failure);
        try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        if (result) |_| {
            try testing.expectEqual(expected.rows, steps.rows);
            try testing.expectEqual(expected.refusals, steps.refusals);
            try testing.expectEqual(expected.problems, steps.problems);
            return false;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            return true;
        }
    }
};

/// Damages `bytes` one to four times, and returns the part that is left.
fn damage(random: std.Random, bytes: []u8) []u8 {
    const page_size: usize = switch (std.mem.readInt(u16, bytes[16..18], .big)) {
        1 => 65536,
        else => |size| size,
    };
    const page_count: u32 = @intCast(bytes.len / page_size);
    var len = bytes.len;
    for (0..random.intRangeAtMost(usize, 1, 4)) |_| {
        const page = bytes[random.uintLessThan(usize, page_count) * page_size ..][0..page_size];
        // On the first page, this hits either the file header or the header of the tree page.
        const start: usize = if (page.ptr == bytes.ptr and random.boolean()) 100 else 0;
        switch (random.enumValue(enum { byte, bit, head, reference, share, copy, fill, cut })) {
            .byte => bytes[random.uintLessThan(usize, bytes.len)] = random.int(u8),
            .bit => bytes[random.uintLessThan(usize, bytes.len)] ^= @as(u8, 1) << random.int(u3),
            // The page type, the counts and the cell pointers.
            .head => page[start + random.uintLessThan(usize, 24)] = if (random.boolean()) random.uintAtMost(u8, 13) else random.int(u8),
            // Page numbers, at the places of a right child, the next overflow page or a freelist entry.
            .reference => {
                const number = switch (random.uintLessThan(u8, 8)) {
                    0 => 0,
                    1 => random.int(u32),
                    else => random.intRangeAtMost(u32, 1, page_count + 1),
                };
                std.mem.writeInt(u32, page[start + random.uintLessThan(usize, 6) * 4 ..][0..4], number, .big);
            },
            .share => shareCells(random, page, if (page.ptr == bytes.ptr) 100 else 0),
            // Two pages now point to the same children or the same content.
            .copy => {
                const source = bytes[random.uintLessThan(usize, page_count) * page_size ..][0..page_size];
                if (source.ptr != page.ptr) @memcpy(page, source);
            },
            .fill => {
                const from = random.uintLessThan(usize, page_size);
                @memset(page[from..][0..random.uintAtMost(usize, page_size - from)], if (random.boolean()) 0 else 0xff);
            },
            .cut => if (random.uintLessThan(u8, 4) == 0) {
                len = random.uintAtMost(usize, bytes.len);
            },
        }
    }
    return bytes[0..len];
}

/// If this is a tree page, points every cell pointer to one of its cells, so that the same child or the same long payload is used many times.
fn shareCells(random: std.Random, page: []u8, start: usize) void {
    const pointers_offset = start + @as(usize, switch (page[start]) {
        2, 5 => 12,
        10, 13 => 8,
        else => return,
    });
    const cell_count = std.mem.readInt(u16, page[start + 3 ..][0..2], .big);
    if (cell_count == 0 or cell_count > (page.len - pointers_offset) / 2) return;
    const pointers = page[pointers_offset..][0 .. @as(usize, cell_count) * 2];
    const chosen = pointers[random.uintLessThan(usize, cell_count) * 2 ..][0..2].*;
    for (0..cell_count) |i| pointers[i * 2 ..][0..2].* = chosen;
}

/// A copy of `sound`, the contents of the fixture `name`, with the damage of round `round`. Seeds `prng` for that round.
fn damagedCopy(arena: Allocator, sound: []const u8, prng: *std.Random.DefaultPrng, name: []const u8, round: usize) ![]u8 {
    prng.* = .init(std.hash.Wyhash.hash(round, name));
    return damage(prng.random(), try arena.dupe(u8, sound));
}

test "damage: broken fixtures end within the limits, and a failure on the way is reported" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var round_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer round_arena.deinit();
    var rows: u64 = 0;
    var refusals: u64 = 0;
    var broken: usize = 0;
    for (try fixtures_tests.listFixtures(arena_state.allocator())) |fixture| {
        const sound = try fixture.read(arena_state.allocator(), "db");
        for (0..options.damage_rounds) |round| {
            errdefer std.debug.print("{s}.db, round {d}\n", .{ fixture.name, round });
            _ = round_arena.reset(.retain_capacity);
            var prng: std.Random.DefaultPrng = undefined;
            const bytes = try damagedCopy(round_arena.allocator(), sound, &prng, fixture.name, round);
            var sample: Sample = undefined;
            try sample.init(bytes);
            defer sample.deinit();
            for (std.enums.values(Work)) |work| {
                errdefer std.debug.print("{t}\n", .{work});
                const usage = try sample.measure(work);
                rows += usage.steps.rows;
                refusals += usage.steps.refusals;
                broken += @intFromBool(usage.steps.problems > 0);
                if (usage.reads > 0) try sample.expectReadFailure(work, prng.random().intRangeAtMost(u64, 1, usage.reads));
                if (usage.allocations > 0) {
                    _ = try sample.failAllocation(work, prng.random().uintLessThan(usize, usage.allocations), usage.steps);
                }
            }
        }
    }
    // Do not pass by damaging nothing or reading nothing.
    try testing.expect(rows > 0);
    try testing.expect(refusals > 0);
    try testing.expect(broken > options.damage_rounds);
}

test "damage: every single failure of a read or an allocation on a sound fixture is reported without a leak" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for (try fixtures_tests.listFixtures(arena_state.allocator())) |fixture| {
        errdefer std.debug.print("{s}.db\n", .{fixture.name});
        var sample: Sample = undefined;
        try sample.init(try fixture.read(arena_state.allocator(), "db"));
        defer sample.deinit();
        for (std.enums.values(Work)) |work| {
            const usage = try sample.measure(work);
            try testing.expectEqual(0, usage.steps.refusals);
            try testing.expectEqual(0, usage.steps.problems);
            for (0..usage.reads) |i| try sample.expectReadFailure(work, i + 1);
            for (0..usage.allocations) |index| try testing.expect(try sample.failAllocation(work, index, usage.steps));
        }
    }
}

/// A file whose `sqlite_schema` has leaves full of long rows that share their bytes. Every row ends at the end of its page.
const SharedRows = struct {
    /// The leaves are the pages from 2 on, and the roots come after them.
    leaf_count: u32,
    /// The number of cells in each leaf.
    cell_count: u32,
    /// Whether every cell pointer of every leaf leads to a row with the same root.
    /// If not, each row starts inside the statement of the previous one and has a root of its own.
    same_root: bool,

    const page_size = 4096;
    /// The offset of the first row in a leaf.
    const first_row = 512;
    /// The part of a row that differs between rows. The rest of the statement is a comment.
    const row_start_len = 16 + sql_start.len;
    const sql_start = "CREATE TABLE t(a)--";

    fn pageCount(self: SharedRows) u32 {
        return 1 + self.leaf_count + if (self.same_root) 1 else self.leaf_count * self.cell_count;
    }

    fn build(self: SharedRows, arena: Allocator) ![]u8 {
        const bytes = try arena.alloc(u8, self.pageCount() * page_size);
        @memset(bytes, 0);
        @memcpy(bytes[0..24], "SQLite format 3\x00\x10\x00\x01\x01\x00\x40\x20\x20");
        std.mem.writeInt(u32, bytes[28..32], self.pageCount(), .big);
        bytes[47] = 4; // The schema format.
        bytes[59] = 1; // UTF-8.

        // Page 1 is an interior page with every leaf as a child.
        const top = bytes[0..page_size];
        const content = page_size - 5 * (self.leaf_count - 1);
        writeTreeHead(top[100..], 5, self.leaf_count - 1, content);
        std.mem.writeInt(u32, top[108..112], self.leaf_count + 1, .big);
        for (0..self.leaf_count - 1) |i| {
            const offset = content + 5 * i;
            std.mem.writeInt(u16, top[112 + 2 * i ..][0..2], @intCast(offset), .big);
            std.mem.writeInt(u32, top[offset..][0..4], @intCast(2 + i), .big);
            top[offset + 4] = @intCast(1 + i);
        }

        for (0..self.leaf_count) |i| {
            const leaf = bytes[(1 + i) * page_size ..][0..page_size];
            writeTreeHead(leaf, 13, self.cell_count, first_row);
            @memset(leaf[first_row..], ' ');
            for (0..self.cell_count) |j| {
                const nth = if (self.same_root) 0 else i * self.cell_count + j;
                const offset = first_row + if (self.same_root) 0 else j * row_start_len;
                std.mem.writeInt(u16, leaf[8 + 2 * j ..][0..2], @intCast(offset), .big);
                const rowid = if (self.same_root) 1 + i else 1 + nth;
                writeRowStart(leaf[offset..], @intCast(rowid), @intCast(2 + self.leaf_count + nth));
            }
        }
        // The roots are empty tables.
        for (1 + self.leaf_count..self.pageCount()) |i| writeTreeHead(bytes[i * page_size ..], 13, 0, page_size);
        return bytes;
    }

    fn writeTreeHead(bytes: []u8, kind: u8, cell_count: u32, content: u32) void {
        bytes[0] = kind;
        std.mem.writeInt(u16, bytes[3..5], @intCast(cell_count), .big);
        std.mem.writeInt(u16, bytes[5..7], @intCast(content), .big);
    }

    /// Writes the start of a table row that fills `cell`.
    fn writeRowStart(cell: []u8, rowid: u7, root: u7) void {
        const payload_len = cell.len - 3;
        const sql_len = cell.len - 16;
        cell[0..16].* = varint(payload_len) ++ [_]u8{ rowid, 7, 13 + 2 * 5, 0, 0, 1 } ++ varint(13 + 2 * sql_len) ++ "table".* ++ [_]u8{root};
        @memcpy(cell[16..][0..sql_start.len], sql_start);
    }

    /// Always 2 bytes, so that the start of every row has the same length.
    fn varint(value: usize) [2]u8 {
        return .{ @intCast(0x80 | value >> 7), @intCast(value & 0x7f) };
    }
};

test "damage: check parses statements in steps that fit the file size, even if rows share their bytes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]SharedRows{
        .{ .leaf_count = 1, .cell_count = 250, .same_root = true },
        .{ .leaf_count = 40, .cell_count = 250, .same_root = true },
        .{ .leaf_count = 1, .cell_count = 100, .same_root = false },
    }) |shape| {
        errdefer std.debug.print("{any}\n", .{shape});
        const bytes = try shape.build(arena);
        var sample: Sample = undefined;
        try sample.init(bytes);
        defer sample.deinit();

        var expected: std.ArrayList(azito.check.Problem) = .empty;
        for (0..shape.leaf_count) |i| {
            const page: u32 = @intCast(2 + i);
            try expected.append(arena, .{ .kind = .block_overlap, .page = page });
            if (shape.same_root) try expected.append(arena, .{ .kind = .rowid_order, .page = page });
        }
        if (shape.same_root) try expected.append(arena, .{ .kind = .used_twice, .page = shape.leaf_count + 2 });
        var report: azito.read_start.Report = .{};
        const problems = try azito.check.check(testing.allocator, sample.raw, &report);
        defer testing.allocator.free(problems);
        try testing.expectEqualSlices(azito.check.Problem, expected.items, problems);

        // A statement is copied before it is parsed, so the bytes allocated are never fewer than the bytes parsed.
        // The rest is for the pages and for the lists of cells and problems.
        const usage = try sample.measure(.check);
        errdefer std.debug.print("{d} bytes allocated for a file of {d} bytes\n", .{ usage.allocated_bytes, bytes.len });
        try testing.expect(usage.allocated_bytes <= 4 * bytes.len);
    }
}

test "damage: the commands end with an exit code on broken fixtures" {
    try workspace.run(testing.allocator, testing.io, runCommands, .{});
}

fn runCommands(space: Workspace) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var round_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer round_arena.deinit();
    var seen: [3]usize = @splat(0);
    for (try fixtures_tests.listFixtures(arena)) |fixture| {
        const sound = try fixture.read(arena, "db");
        const tables = try tableNames(arena, sound);
        for (0..options.damage_rounds) |round| {
            errdefer std.debug.print("{s}.db, round {d}\n", .{ fixture.name, round });
            _ = round_arena.reset(.retain_capacity);
            var prng: std.Random.DefaultPrng = undefined;
            const bytes = try damagedCopy(round_arena.allocator(), sound, &prng, fixture.name, round);
            try space.dir.writeFile(space.io, .{ .sub_path = "broken.db", .data = bytes });
            seen[try runCommand(space, &.{ "tables", "broken.db" })] += 1;
            seen[try runCommand(space, &.{ "check", "broken.db" })] += 1;
            const table = tables[prng.random().uintLessThan(usize, tables.len)];
            for ([_][]const []const u8{ &.{ "dump", "broken.db", table }, &.{ "dump", "--canonical", "broken.db", table } }) |args| {
                seen[try runCommand(space, args)] += 1;
            }
        }
    }
    for (seen) |count| try testing.expect(count > 0);
}

/// Runs the command and returns its exit code. It explains itself only if it could not finish.
fn runCommand(space: Workspace, args: []const []const u8) !u8 {
    errdefer std.debug.print("azito {s}\n", .{args[0]});
    var out: Io.Writer.Discarding = .init(&.{});
    var log_buffer: [1024]u8 = undefined;
    var log: Io.Writer = .fixed(&log_buffer);
    const code = try cli.run(.{ .gpa = testing.allocator, .io = space.io, .dir = space.dir, .out = &out.writer, .log = &log }, args);
    try testing.expect(code <= cli.exit_failure);
    try testing.expect(code != cli.exit_problems or std.mem.eql(u8, args[0], "check"));
    try testing.expectEqual(code == cli.exit_failure, log.buffered().len > 0);
    return code;
}

fn tableNames(arena: Allocator, bytes: []const u8) ![]const []const u8 {
    var sample: Sample = undefined;
    try sample.init(bytes);
    defer sample.deinit();
    const db: *azito.Database = try .open(testing.allocator, sample.raw, .{});
    defer db.close();
    var names: std.ArrayList([]const u8) = .empty;
    for (try db.entries()) |entry| if (entry.object == .table) try names.append(arena, try arena.dupe(u8, entry.name));
    return names.items;
}

const Split = enum { complete, refused };

/// Splits `source` to its end or to the first unreadable part. Every step must move forward and stay inside `source`.
fn splitTokens(arena: Allocator, source: []const u8) !Split {
    errdefer std.debug.print("source: {X}\n", .{source});
    // Copy to the exact length, so that no readable bytes are left after the end.
    var tokenizer: azito.sql_token.Tokenizer = .{ .source = try arena.dupe(u8, source) };
    var end: usize = 0;
    while (tokenizer.next()) |maybe_token| {
        const token = maybe_token orelse {
            try testing.expectEqual(source.len, tokenizer.index);
            return .complete;
        };
        try testing.expect(token.start >= end and token.end > token.start and token.end <= source.len);
        end = token.end;
        const text = source[token.start..token.end];
        for ([_]bool{ false, true }) |negative| {
            if (token.tag == .number) _ = azito.sql_token.readNumber(arena, text, negative) catch |err| switch (err) {
                error.Unreadable, error.HexTooBig => {},
                error.OutOfMemory => |e| return e,
            };
        }
        if (token.tag == .variable) _ = azito.sql_token.variableNumber(text) catch |err| switch (err) {
            error.VariableOutOfRange => {},
        };
    } else |err| switch (err) {
        error.Unreadable => {
            const span = tokenizer.unreadable.?;
            try testing.expect(span.start >= end and span.end > span.start and span.end <= source.len);
            return .refused;
        },
    }
}

test "damage: any bytes split into tokens or are refused at a place inside them" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var counts: std.EnumArray(Split, usize) = .initFill(0);
    // Every pair of bytes.
    for (0..0x10000) |pair| {
        _ = arena.reset(.retain_capacity);
        counts.getPtr(try splitTokens(arena.allocator(), &.{ @intCast(pair >> 8), @intCast(pair & 0xff) })).* += 1;
    }
    // Longer ones, mostly of the characters that start or end something.
    const common = "\"'`[]()-->>/**/<=!|$@#:::?0011_xXeE.+a \n\x0b;\xef\xbb\xbf";
    var prng: std.Random.DefaultPrng = .init(4);
    const random = prng.random();
    for (0..100_000) |_| {
        _ = arena.reset(.retain_capacity);
        var buffer: [40]u8 = undefined;
        const source = buffer[0..random.uintAtMost(usize, buffer.len)];
        for (source) |*byte| byte.* = if (random.uintLessThan(u8, 16) == 0) random.int(u8) else common[random.uintLessThan(usize, common.len)];
        counts.getPtr(try splitTokens(arena.allocator(), source)).* += 1;
    }
    for (counts.values) |count| try testing.expect(count > 1000);
}

/// Records the lock on a file that no other process uses. Only one can be used at a time.
const WatchedLock = struct {
    var vtable: Storage.VTable = undefined;
    var level: Storage.LockLevel = undefined;

    /// Returns a handle to the same thing as `file`. Only `file` needs to be closed.
    fn wrap(file: Storage) Storage {
        vtable = file.vtable.*;
        vtable.lock = set;
        vtable.unlock = set;
        level = .none;
        return .{ .ptr = file.ptr, .vtable = &vtable };
    }

    fn set(_: *anyopaque, wanted: Storage.LockLevel) Storage.Error!void {
        level = wanted;
    }
};

/// How a statement ended. Two that are equal gave the same rows, and then the same error if there was one.
const Answer = struct {
    refusal: ?anyerror = null,
    rows: usize = 0,
    /// Of all values.
    hash: u64 = 0,

    /// More rows than any table that is used here has.
    const max_rows = 10_000;

    /// Runs `sql` to its end or to its first error, and checks that the lock is held no longer than that.
    fn of(db: *azito.Database, sql: []const u8) !Answer {
        defer testing.expectEqual(.none, WatchedLock.level) catch @panic("a lock is left");
        var answer: Answer = .{};
        var rows = db.query(sql) catch |err| return answer.refuse(err);
        defer rows.deinit();
        try answer.take(&rows);
        return answer;
    }

    /// Like `of`, but prepares the statement, gives a value to each variable, and runs it twice.
    fn ofPrepared(db: *azito.Database, sql: []const u8) !Answer {
        defer testing.expectEqual(.none, WatchedLock.level) catch @panic("a lock is left");
        var answer: Answer = .{};
        const statement = db.prepare(sql) catch |err| return answer.refuse(err);
        defer statement.deinit();
        for (0..2) |_| {
            try testing.expectEqual(.none, WatchedLock.level);
            for (1..statement.values.len + 1) |number| {
                statement.bind(number, .{ .text = .{ .bytes = "1", .encoding = .utf8 } }) catch |err| return answer.refuse(err);
            }
            var rows = statement.query() catch |err| return answer.refuse(err);
            defer rows.deinit();
            try answer.take(&rows);
        }
        return answer;
    }

    fn take(self: *Answer, rows: *azito.query.Rows) !void {
        var hasher: std.hash.Wyhash = .init(self.hash);
        while (rows.next() catch |err| {
            _ = try self.refuse(err);
            // Asking again changes nothing.
            return testing.expectError(err, rows.next());
        }) |row| {
            self.rows += 1;
            if (self.rows > max_rows) return error.TooManyRows;
            for (row) |value| {
                hasher.update(@tagName(value));
                switch (value) {
                    .null => {},
                    .integer => |integer| hasher.update(std.mem.asBytes(&integer)),
                    .real => |real| hasher.update(std.mem.asBytes(&real)),
                    .text => |text| hasher.update(text.bytes),
                    .blob => |bytes| hasher.update(bytes),
                }
            }
        }
        self.hash = hasher.final();
    }

    /// The file is sound and there is enough memory, so only the statement can be a reason to refuse it.
    fn refuse(self: *Answer, err: anyerror) !Answer {
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InputOutput, error.NotADatabase, error.Corrupt, error.Busy, error.SchemaChanged => {
                std.debug.print("unexpected error: {t}\n", .{err});
                return error.UnexpectedError;
            },
            else => self.refusal = err,
        }
        return self.*;
    }
};

/// A database that is open and whose allocations can be made to fail.
const Target = struct {
    sample: Sample,
    failing: testing.FailingAllocator,
    db: *azito.Database,

    fn init(self: *Target, bytes: []const u8) !void {
        try self.sample.init(bytes);
        errdefer self.sample.deinit();
        self.failing = .init(testing.allocator, .{ .resize_fail_index = 0 });
        self.db = try .open(self.failing.allocator(), WatchedLock.wrap(self.sample.raw), .{});
    }

    fn deinit(self: *Target) void {
        self.db.close();
        self.sample.deinit();
    }

    const Way = enum { query, prepare };

    fn run(self: *Target, way: Way, sql: []const u8) !Answer {
        return switch (way) {
            .query => .of(self.db, sql),
            .prepare => .ofPrepared(self.db, sql),
        };
    }

    const Measured = struct { answer: Answer, allocations: usize };

    /// Runs `sql` without a failure, and checks that it gives the same answer twice and keeps no memory.
    fn measure(self: *Target, way: Way, sql: []const u8) !Measured {
        errdefer std.debug.print("{t}: {s}\n{X}\n", .{ way, sql, sql });
        // The first time, pages can come into the cache, which stay there.
        const answer = try self.run(way, sql);
        const before_run = self.held();
        const allocations_before = self.failing.alloc_index;
        try testing.expectEqualDeep(answer, try self.run(way, sql));
        try testing.expectEqual(before_run, self.held());
        return .{ .answer = answer, .allocations = self.failing.alloc_index - allocations_before };
    }

    /// Runs `sql` with failing allocations from the one with this index on, counting from 0. Returns whether that gives
    /// `error.OutOfMemory`. If not, the answer has to be the same, because `ArenaAllocator.reset` can go on without new memory.
    fn failAllocation(self: *Target, way: Way, sql: []const u8, index: usize, expected: Answer) !bool {
        errdefer std.debug.print("{t}, allocation {d} fails: {s}\n{X}\n", .{ way, index, sql, sql });
        const before_run = self.held();
        self.failing.has_induced_failure = false;
        self.failing.fail_index = self.failing.alloc_index + index;
        const result = self.run(way, sql);
        self.failing.fail_index = std.math.maxInt(usize);
        try testing.expect(self.failing.has_induced_failure);
        try testing.expectEqual(before_run, self.held());
        if (result) |answer| {
            try testing.expectEqualDeep(expected, answer);
            return false;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            return true;
        }
    }

    /// How many bytes are allocated now.
    fn held(self: *const Target) usize {
        return self.failing.allocated_bytes - self.failing.freed_bytes;
    }
};

/// Words and signs that mean something in a statement.
const sql_words = [_][]const u8{
    "SELECT", "DISTINCT", "ALL",   "FROM",   "WHERE",     "GROUP BY",  "HAVING", "ORDER BY",      "LIMIT",         "OFFSET", "AS",                  "AND",   "OR",      "NOT",    "NULL", "IS",
    "IN",     "BETWEEN",  "LIKE",  "GLOB",   "ESCAPE",    "CASE",      "WHEN",   "THEN",          "ELSE",          "END",    "CAST",                "CAST(", "COLLATE", "nocase", "nope", "ISNULL",
    "k",      "a",        "t1",    "rowid",  "z",         "*",         ",",      ".",             "(",             ")",      ";",                   "=",     "<",       "||",     "-",    "+",
    "~",      "->",       "count", "count(", "max(",      "sum(",      "abs(",   "hex(",          "group_concat(", "0x1F",   "9223372036854775808", "1e999", "''",      "'",      "\"",   "x'00'",
    "x'0",    "?",        "?2",    "?0",     ":a",        "@a",        "--",     "/*",            "*/",            "\x00",   "\xff",
    "列",
    "1",      "2",        "0",     "UNION",  "UNION ALL", "INTERSECT", "EXCEPT", "UNION SELECT ",
};

/// Damages `sound` one to four times, mostly once. `other` is a statement that parts can come from.
fn damageSql(arena: Allocator, random: std.Random, sound: []const u8, other: []const u8) ![]const u8 {
    var sql: std.ArrayList(u8) = .empty;
    try sql.appendSlice(arena, sound);
    for (0..if (random.boolean()) 1 else random.intRangeAtMost(usize, 1, 4)) |_| {
        if (sql.items.len == 0) break;
        const place = random.uintLessThan(usize, sql.items.len);
        const token = pickToken(random, sql.items);
        const token_len = token.end - token.start;
        const Kind = enum { exchange, byte, bit, insert, remove, cut, word, drop, repeat, swap, borrow, join };
        switch (if (random.boolean()) Kind.exchange else random.enumValue(Kind)) {
            .byte => sql.items[place] = random.int(u8),
            .bit => sql.items[place] ^= @as(u8, 1) << random.int(u3),
            .insert => try sql.insert(arena, place, random.int(u8)),
            .remove => try sql.replaceRange(arena, place, random.uintAtMost(usize, @min(20, sql.items.len - place)), ""),
            .cut => sql.shrinkRetainingCapacity(place),
            .word => {
                const word = sql_words[random.uintLessThan(usize, sql_words.len)];
                try sql.insertSlice(arena, token.start, try std.mem.concat(arena, u8, &.{ word, " " }));
            },
            // These keep the tokens whole, so that more of the statements can be read.
            .drop => try sql.replaceRange(arena, token.start, token_len, ""),
            .repeat => try sql.insertSlice(arena, token.end, try std.mem.concat(arena, u8, &.{ " ", sql.items[token.start..token.end] })),
            .swap => {
                const second = pickToken(random, sql.items);
                if (second.start < token.end) continue;
                const swapped = try std.mem.concat(arena, u8, &.{ sql.items[second.start..second.end], sql.items[token.end..second.start], sql.items[token.start..token.end] });
                try sql.replaceRange(arena, token.start, second.end - token.start, swapped);
            },
            .borrow => {
                const borrowed = pickToken(random, other);
                try sql.replaceRange(arena, token.start, token_len, other[borrowed.start..borrowed.end]);
            },
            // Another token of the same kind, so that the grammar often stays right.
            .exchange => for (0..8) |_| {
                const candidate = pickToken(random, other);
                if (kindOf(other, candidate) != kindOf(sql.items, token)) continue;
                try sql.replaceRange(arena, token.start, token_len, other[candidate.start..candidate.end]);
                break;
            },
            // The end of another statement.
            .join => {
                sql.shrinkRetainingCapacity(token.start);
                try sql.appendSlice(arena, other[pickToken(random, other).start..]);
            },
        }
    }
    return sql.items;
}

const TokenKind = enum { none, keyword, name, value, sign };

fn kindOf(source: []const u8, token: azito.sql_token.Span) TokenKind {
    if (token.start == token.end) return .none;
    const text = source[token.start..token.end];
    return switch (text[0]) {
        '0'...'9', '\'' => .value,
        'A'...'Z' => .keyword,
        'a'...'z', '"', '[', '`' => .name,
        else => .sign,
    };
}

/// One of the tokens before the first place that cannot be read. It is empty if there is none.
fn pickToken(random: std.Random, source: []const u8) azito.sql_token.Span {
    var tokenizer: azito.sql_token.Tokenizer = .{ .source = source };
    var picked: azito.sql_token.Span = .{ .start = 0, .end = 0 };
    var count: usize = 0;
    while (tokenizer.next() catch null) |token| {
        count += 1;
        if (random.uintLessThan(usize, count) == 0) picked = .{ .start = token.start, .end = token.end };
    }
    return picked;
}

/// Statements on `t1`, which every script has, with what the random ones have too seldom or not at all.
const fixed_statements = [_][]const u8{
    "SELECT * FROM t1",
    "SELECT k || (a || b) || 'x', upper(hex(a)), CAST(b AS TEXT) FROM t1 WHERE k || a LIKE '%1%' ESCAPE '!' OR a IS NOT NULL",
    "SELECT DISTINCT a, replace(b, 'a', a) AS z FROM t1 ORDER BY z || a, k LIMIT 3 OFFSET 1",
    "SELECT a, count(*), sum(k), total(b), avg(b), min(a), max(b), group_concat(a, '-'), count(DISTINCT b), group_concat(DISTINCT a) FROM t1",
    "SELECT typeof(a) AS z, group_concat(b, a), max(a || b) FROM t1 GROUP BY z, b COLLATE nocase HAVING count(*) > 0 AND z <> 'x' ORDER BY max(b) DESC, z",
    "SELECT DISTINCT count(DISTINCT a) FROM t1 GROUP BY b ORDER BY 1",
    "SELECT a FROM t1 WHERE k IN (1, '2' || '', 3, ?1) AND a IN (a, ?2 || 'x', 1, 2) IS NOT NULL",
    "SELECT ?1 || :name, a FROM t1 WHERE a > :name OR b BETWEEN ? AND ?1 || 'z' ORDER BY ? || a LIMIT ?1 || '0'",
    "SELECT rowid, a FROM t1 WHERE (rowid IN (1, 3, '5' || '', 7) OR rowid > 20) AND rowid < 40 || '' ORDER BY rowid DESC",
    "SELECT max(rowid), a || 'x' FROM t1 WHERE rowid < 9 || ''",
    "SELECT rowid, count(*), a || b FROM t1 GROUP BY rowid, a || 'x' LIMIT 2",
    "SELECT CASE a WHEN b || '' THEN 1 WHEN 2 THEN a || '1' ELSE coalesce(NULL, b, a) END, round(1.25, 1), quote(a), trim(b, a) FROM t1",
    "SELECT x.a || y.b, y.k || 'x' FROM t1 x JOIN t1 y ON x.a || '' IS NOT y.b || 'x' WHERE x.b IS NOT 'x' || '' LIMIT 3",
    "SELECT x.a || y.b FROM t1 x CROSS JOIN t1 y WHERE x.rowid IN (1, '2' || '', 3) AND y.rowid < 4 ORDER BY y.a || x.a, 1",
    "SELECT abs(-9223372036854775808 + 0 * k) FROM t1",
    "SELECT a || 'x', k FROM t1 UNION ALL SELECT k, b || ?1 FROM t1 LIMIT 9 OFFSET '1' || ''",
    "SELECT a || 'x' AS z, k FROM t1 UNION ALL SELECT DISTINCT b || 'y', max(k) FROM t1 GROUP BY b ORDER BY z DESC, k LIMIT 5 OFFSET 2",
    "SELECT a || '', b FROM t1 UNION SELECT b, a || '' FROM t1 INTERSECT SELECT a || '', b FROM t1 EXCEPT SELECT b, k FROM t1 UNION ALL SELECT 'z' || a, 1 FROM t1 ORDER BY b",
    "SELECT x.a || y.b FROM t1 x JOIN t1 y ON x.k = y.a UNION SELECT 1 EXCEPT SELECT 2 COLLATE nope ORDER BY 1 COLLATE nocase",
    "SELECT z || 'y', count(*) FROM (SELECT a || 'x' AS z, k FROM t1 WHERE k < ?1 || '9') WHERE z <> 'x' GROUP BY z",
    "SELECT x.z, y.m FROM (SELECT DISTINCT a || 'x' AS z, k FROM t1) x LEFT JOIN (SELECT k, max(b || 'y') AS m FROM t1 GROUP BY k UNION ALL SELECT 1, 'z' ORDER BY 1 LIMIT 9) y ON x.k = y.k AND y.m > ''",
    "SELECT z FROM (SELECT z FROM (SELECT a || 'x' AS z, k FROM t1 UNION ALL SELECT b || 'y', k FROM t1) WHERE k > 1 ORDER BY z LIMIT 5) UNION SELECT 1",
    "SELECT 1, 2 UNION SELECT a FROM t1",
    "SELECT nope(a), \"no\"\"pe\" FROM t1",
    "SELECT a FROM t1 WHERE 'open",
    "SELECT 1 + x'00', 'it''s', [a b], ? FROM t1 GROUP",
};

test "damage: broken statements are answered or refused, and running out of memory in one is reported" {
    try oracle.forEach(runBrokenStatements);
}

fn runBrokenStatements(space: Workspace, sqlite3: oracle.Sqlite3) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var answered: usize = 0;
    var rows: usize = 0;
    var refusals: std.AutoArrayHashMapUnmanaged(anyerror, void) = .empty;
    var refused: usize = 0;
    for (0..options.damage_rounds) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        _ = arena_state.reset(.retain_capacity);
        refusals = .empty;
        const script = try query_gen.generate(arena, seed);
        var target: Target = undefined;
        try target.init(try createDatabase(arena, space, sqlite3, script.setup));
        defer target.deinit();
        var prng: std.Random.DefaultPrng = .init(seed);
        const random = prng.random();
        for (script.queries) |query| for (0..4) |_| {
            const other = script.queries[random.uintLessThan(usize, script.queries.len)].sql;
            const sql = try damageSql(arena, random, query.sql, other);
            const way = random.enumValue(Target.Way);
            const measured = try target.measure(way, sql);
            rows += measured.answer.rows;
            if (measured.answer.refusal) |err| {
                refused += 1;
                try refusals.put(arena, err, {});
            } else answered += 1;
            if (measured.allocations > 0) {
                _ = try target.failAllocation(way, sql, random.uintLessThan(usize, measured.allocations), measured.answer);
            }
        };
        // Not all for the same reason.
        try testing.expect(refusals.count() > 5);
    }
    // Do not pass by breaking nothing, or by breaking everything.
    try testing.expect(answered > 20 * options.damage_rounds);
    try testing.expect(refused > 20 * options.damage_rounds);
    try testing.expect(rows > 0);
}

/// Returns the content of a new file that sqlite3 makes with `sql`.
fn createDatabase(arena: Allocator, space: Workspace, sqlite3: oracle.Sqlite3, sql: []const u8) ![]const u8 {
    const name = "statements.db";
    space.dir.deleteFile(space.io, name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    };
    try query_tests.create(arena, space, sqlite3, name, sql);
    return space.dir.readFileAlloc(space.io, name, arena, .unlimited);
}

test "damage: every single failure of an allocation while a statement runs is reported without a leak or a lock" {
    try oracle.forEach(runFailingStatements);
}

fn runFailingStatements(space: Workspace, sqlite3: oracle.Sqlite3) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (0..3) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        _ = arena_state.reset(.retain_capacity);
        const script = try query_gen.generate(arena, seed);
        var target: Target = undefined;
        try target.init(try createDatabase(arena, space, sqlite3, script.setup));
        defer target.deinit();
        var statements: std.ArrayList([]const u8) = .empty;
        try statements.appendSlice(arena, &fixed_statements);
        for (script.queries) |query| try statements.append(arena, query.sql);
        for (statements.items) |sql| try failEveryAllocation(&target, sql);
    }

    // Each statement finds 400 rows with an index, so that what is kept of them does not fit in memory that is there already.
    _ = arena_state.reset(.retain_capacity);
    var target: Target = undefined;
    try target.init(try createDatabase(arena, space, sqlite3,
        \\CREATE TABLE t(id INTEGER PRIMARY KEY, a INT, b INT);
        \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 800) INSERT INTO t SELECT i, i % 2, i FROM n;
        \\CREATE INDEX ta ON t(a);
        \\CREATE TABLE w(id INT PRIMARY KEY, a INT, b INT) WITHOUT ROWID;
        \\INSERT INTO w SELECT * FROM t;
        \\CREATE INDEX wa ON w(a);
    ));
    defer target.deinit();
    for ([_][]const u8{
        // The index has all that is needed.
        "SELECT id, a FROM t WHERE a = 1",
        "SELECT sum(id) FROM t WHERE a = 1 AND id > 10",
        "SELECT id, a FROM w WHERE a = 1",
        // The table is needed too.
        "SELECT b FROM t WHERE a = 1",
        "SELECT b FROM w WHERE a = 1",
        // The index gives the rows in order.
        "SELECT id, a FROM t ORDER BY a, id LIMIT 20",
        "SELECT b FROM t ORDER BY a DESC LIMIT 9",
        "SELECT b FROM w ORDER BY a LIMIT 9",
        "SELECT id, b FROM w ORDER BY id DESC LIMIT 9",
        "SELECT min(a), b FROM w WHERE b > 9",
        // The index is searched for each row of another table, and finds no row, or 400.
        "SELECT y.b FROM t x LEFT JOIN t y ON y.a = x.id WHERE x.id IN (1, 9)",
        "SELECT y.id FROM t x LEFT JOIN t y ON y.a = x.id AND y.id > 10 WHERE x.id IN (1, 9)",
        "SELECT y.b FROM t x LEFT JOIN w y ON y.a = x.id WHERE x.id IN (1, 9)",
        "SELECT y.b FROM t x JOIN w y ON y.id = x.id WHERE x.id < 4 ORDER BY y.b",
        "SELECT y.b FROM t x JOIN w y ON y.a = 1 WHERE x.id < 3",
        // The second table is read first.
        "SELECT y.b FROM t y JOIN w x ON y.a = +x.id WHERE x.id IN (1, 9)",
        "SELECT DISTINCT y.b % 7 FROM w y, t x WHERE y.a = +x.id AND x.id IN (1, 9) ORDER BY 1",
        // The rows are kept, all of them or those that an index finds.
        "SELECT y.id, x.id || 'x' FROM t x LEFT JOIN t y ON y.b = x.id || '' WHERE x.id IN (1, 2, 9)",
        "SELECT y.a FROM t x JOIN w y ON y.b IS x.id AND y.a = 1 WHERE x.id IN (1, 2, 9)",
        // The same through a `SELECT`, and with all of its rows kept.
        "SELECT b FROM (SELECT b FROM t WHERE a = 1 UNION ALL SELECT id FROM w WHERE a = 1)",
        "SELECT y.b, x.id || 'x' FROM t x LEFT JOIN (SELECT b, a FROM t LIMIT 300) y ON y.b = x.id AND y.a = 1 WHERE x.id IN (1, 2, 9)",
    }) |sql| try failEveryAllocation(&target, sql);
}

/// Runs `sql` once for each of its allocations, which then fails with all later ones.
fn failEveryAllocation(target: *Target, sql: []const u8) !void {
    for (std.enums.values(Target.Way)) |way| {
        const measured = try target.measure(way, sql);
        try testing.expect(measured.allocations > 0);
        var reported: usize = 0;
        for (0..measured.allocations) |index| reported += @intFromBool(try target.failAllocation(way, sql, index, measured.answer));
        try testing.expect(reported > 0);
        // The same connection still gives the same answer.
        try testing.expectEqualDeep(measured, try target.measure(way, sql));
    }
}

test "damage: random bytes and random words are answered or refused as a statement" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bytes = try Io.Dir.cwd().readFileAlloc(testing.io, people_path, testing.allocator, .unlimited);
    defer testing.allocator.free(bytes);
    var target: Target = undefined;
    try target.init(bytes);
    defer target.deinit();
    var prng: std.Random.DefaultPrng = .init(options.damage_rounds);
    const random = prng.random();
    const Kind = enum { bytes, after_select, words, words_after_select };
    var answered: std.EnumArray(Kind, usize) = .initFill(0);
    var refused: std.EnumArray(Kind, usize) = .initFill(0);
    for (0..1000 * options.damage_rounds) |round| {
        errdefer std.debug.print("round {d}\n", .{round});
        _ = arena_state.reset(.retain_capacity);
        const kind = random.enumValue(Kind);
        var sql: std.ArrayList(u8) = .empty;
        if (kind == .after_select or kind == .words_after_select) try sql.appendSlice(arena, "SELECT ");
        switch (kind) {
            .bytes, .after_select => for (0..random.uintAtMost(usize, 30)) |_| try sql.append(arena, random.int(u8)),
            .words, .words_after_select => for (0..random.uintAtMost(usize, 12)) |_| {
                try sql.appendSlice(arena, sql_words[random.uintLessThan(usize, sql_words.len)]);
                if (random.boolean()) try sql.append(arena, ' ');
            },
        }
        const measured = try target.measure(random.enumValue(Target.Way), sql.items);
        (if (measured.answer.refusal == null) &answered else &refused).getPtr(kind).* += 1;
    }
    for (refused.values) |count| try testing.expect(count > 100 * options.damage_rounds);
    try testing.expect(answered.get(.words_after_select) > options.damage_rounds);
}

const people_path = "test/fixtures/reserved-0.db";

/// The size of the stack that the main thread of a program usually has.
const usual_stack_size = 8 * 1024 * 1024;

/// Calls `function` in a thread with a usual stack. `zig build` gives its tests a larger one.
fn withUsualStack(comptime function: fn () anyerror!void) !void {
    var result: anyerror!void = {};
    const thread: std.Thread = try .spawn(.{ .stack_size = usual_stack_size }, struct {
        fn run(out: *anyerror!void) void {
            out.* = function();
        }
    }.run, .{&result});
    thread.join();
    try result;
}

/// Runs large statements on the table `people` with a limit for the memory.
const Bounded = struct {
    /// No statement here is longer than about 250,000 bytes, unless it makes only a small tree.
    const max_memory = 256 * 1024 * 1024;
    const Limited = std.heap.DebugAllocator(.{ .enable_memory_limit = true, .stack_trace_frames = 0 });

    limited: Limited,
    sample: Sample,
    db: *azito.Database,

    /// `max_held` is that of `Database.Options`.
    fn init(self: *Bounded, max_held: usize) !void {
        const bytes = try Io.Dir.cwd().readFileAlloc(testing.io, people_path, testing.allocator, .unlimited);
        defer testing.allocator.free(bytes);
        self.limited = .init;
        self.limited.requested_memory_limit = max_memory;
        try self.sample.init(bytes);
        errdefer self.sample.deinit();
        self.db = try .open(self.limited.allocator(), WatchedLock.wrap(self.sample.raw), .{ .max_held = max_held });
    }

    fn deinit(self: *Bounded) void {
        self.db.close();
        self.sample.deinit();
        if (self.limited.deinit() == .leak) @panic("a statement left memory");
    }

    /// `expected` is null if the statement has an answer. Fails with `error.OutOfMemory` if it needs more than `max_memory`.
    fn expect(self: *Bounded, expected: ?anyerror, sql: []const u8) !void {
        errdefer std.debug.print("{d} bytes: {s} ... {s}\n", .{ sql.len, sql[0..@min(sql.len, 60)], sql[sql.len -| 60..] });
        const answer: Answer = try .of(self.db, sql);
        try testing.expectEqual(expected, answer.refusal);
    }
};

/// `middle` with `before` and `after` around it `count` times, and then `head` and `tail` around that.
fn nested(arena: Allocator, head: []const u8, before: []const u8, count: usize, middle: []const u8, after: []const u8, tail: []const u8) ![]const u8 {
    var sql: std.ArrayList(u8) = .empty;
    try sql.appendSlice(arena, head);
    for (0..count) |_| try sql.appendSlice(arena, before);
    try sql.appendSlice(arena, middle);
    for (0..count) |_| try sql.appendSlice(arena, after);
    try sql.appendSlice(arena, tail);
    return sql.items;
}

test "damage: long statements are answered or refused with limited memory" {
    try withUsualStack(runLongStatements);
}

fn runLongStatements() !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    var bounded: Bounded = undefined;
    try bounded.init(azito.evaluate.max_held);
    defer bounded.deinit();
    const max_len = azito.query.max_len;
    // How many times a part is there, how the statement ends, and what is around the part.
    for ([_]struct { usize, ?anyerror, []const u8, []const u8, []const u8, []const u8, []const u8 }{
        // Many items.
        .{ 100_000, null, "SELECT 1 IN (", "1,", "1", "", ")" },
        .{ 50_000, null, "SELECT name FROM people WHERE age IN (", "age,", "1", "", ")" },
        .{ 50_000, null, "SELECT name FROM people WHERE rowid IN (", "1,", "2", "", ")" },
        .{ 20_000, null, "SELECT 1 IN (", "abs(1),", "1", "", ")" },
        .{ 20_000, error.VariableOutOfRange, "SELECT ", "?,?,", "?", "", "" },
        .{ 10_000, null, "SELECT CASE 1 ", "WHEN 0 THEN 1 ", "", "", "END" },
        .{ 1_001, error.WrongArgumentCount, "SELECT max(", "1,", "1", "", ")" },
        .{ 50_000, error.WrongArgumentCount, "SELECT coalesce(", "1,", "1", "", ")" },
        .{ 20_000, null, "SELECT count(*) IN (", "count(*),", "1", "", ") FROM people" },
        // Many columns and terms.
        .{ 1_999, null, "SELECT ", "1,", "1", "", "" },
        .{ 2_000, error.TooManyColumns, "SELECT ", "1,", "1", "", "" },
        .{ 100_000, error.TooManyColumns, "SELECT ", "1,", "1", "", "" },
        .{ 100_000, error.TooManyColumns, "SELECT ", "*,", "*", "", " FROM people" },
        .{ 1_999, null, "SELECT name FROM people ORDER BY ", "age,", "age", "", "" },
        .{ 50_000, error.TooManyColumns, "SELECT name FROM people ORDER BY ", "1,", "1", "", "" },
        .{ 1_999, null, "SELECT name FROM people GROUP BY ", "1,", "1", "", "" },
        .{ 50_000, error.TooManyColumns, "SELECT name FROM people GROUP BY ", "1,", "1", "", "" },
        // Many `SELECT`s, and many columns or terms in each of them.
        .{ 499, null, "", "SELECT name, 'x' FROM people UNION ALL ", "SELECT 1, 2", "", "" },
        .{ 499, null, "", "SELECT name, 'x' FROM people UNION ", "SELECT 1, 2", "", " ORDER BY 1 LIMIT 5" },
        .{ 499, null, "", "SELECT x.* FROM people x, people y WHERE x.rowid = y.rowid EXCEPT ", "SELECT * FROM people", "", "" },
        .{ 500, error.TooManySelects, "", "SELECT 1 INTERSECT ", "SELECT 1", "", "" },
        .{ 20_000, error.TooManySelects, "", "SELECT 1 UNION ", "SELECT 1", "", "" },
        .{ 1_999, null, "SELECT name FROM people UNION ALL SELECT age FROM people ORDER BY ", "age,", "age", "", " LIMIT 3" },
        .{ 1_999, null, "SELECT name FROM people UNION SELECT age FROM people ORDER BY ", "age,", "age", "", "" },
        .{ 50_000, error.TooManyColumns, "SELECT name FROM people UNION SELECT age FROM people ORDER BY ", "1,", "1", "", "" },
        // One long token, and tokens that make no tree.
        .{ max_len - 9, null, "SELECT '", "a", "", "", "'" },
        .{ max_len - 8, error.StatementTooLong, "SELECT '", "a", "", "", "'" },
        .{ max_len - 9, error.UnknownColumn, "SELECT \"", "a", "", "", "\"" },
        .{ max_len - 8, null, "SELECT 1", " ", "", "", "" },
        .{ max_len - 1, error.NotOneStatement, "", ";", ";", "", "" },
        .{ 50_000_000, error.StatementTooLong, "SELECT ", "1,", "1", "", "" },
        .{ 300_000, error.Syntax, "SELECT ", "(", "", "", "" },
        .{ 300_000, null, "SELECT ", "(", "1", ")", "" },
        .{ 100_000, error.Syntax, "SELECT ", "f(", "", "", "" },
        .{ 50_000, error.Syntax, "SELECT ", "CASE WHEN ", "", "", "" },
        // A name that stands for a large expression many times.
        .{ 100_000, error.StatementTooLarge, "SELECT 1 IN (1,2,3,4,5,6,7,8,9,10,11,12) AS z FROM people WHERE 1 IN (", "z,", "z", "", ")" },
        .{ 100_000, error.StatementTooLarge, "SELECT 1 IN (1,2,3,4,5,6,7,8,9,10,11,12) AS z FROM people GROUP BY age HAVING age IN (", "z,", "z", "", ")" },
        .{ 20_000, null, "SELECT 1 IN (1,2,3,4,5,6,7,8,9,10,11,12) AS z FROM people WHERE 1 IN (", "z,", "z", "", ")" },
    }) |case| {
        const count, const expected, const head, const before, const middle, const after, const tail = case;
        _ = arena_state.reset(.free_all);
        try bounded.expect(expected, try nested(arena_state.allocator(), head, before, count, middle, after, tail));
    }

    // A `*` is short, but it stands for three columns in every `SELECT`.
    _ = arena_state.reset(.free_all);
    const wide = try nested(arena_state.allocator(), "SELECT ", "*,", 199, "*", "", " FROM people");
    const more = try std.mem.concat(arena_state.allocator(), u8, &.{ wide, " UNION ALL " });
    try bounded.expect(null, try nested(arena_state.allocator(), "", more, 499, wide, "", ""));

    // Many names of variables, each of them many times.
    _ = arena_state.reset(.free_all);
    var names: std.ArrayList(u8) = .empty;
    try names.appendSlice(arena_state.allocator(), "SELECT 1 IN (1");
    for (0..60_000) |i| try names.print(arena_state.allocator(), ",:v{d}", .{i % 20_000});
    try names.append(arena_state.allocator(), ')');
    try bounded.expect(null, names.items);

    // Conditions beside a long list of rowids, which are not all in one range.
    _ = arena_state.reset(.free_all);
    var list: std.ArrayList(u8) = .empty;
    for (0..20_000) |i| try list.print(arena_state.allocator(), "{d},", .{2 * i + 100});
    for ([_][2][]const u8{ .{ " AND rowid > 0", "" }, .{ " AND (rowid = 1", ")" }, .{ " OR rowid = 9", "" } }) |form| {
        const start = try std.mem.concat(arena_state.allocator(), u8, &.{ "rowid IN (", list.items, "1)" });
        const deep = try nested(arena_state.allocator(), start, form[0], 900, "", form[1], "");
        try bounded.expect(null, try std.mem.concat(arena_state.allocator(), u8, &.{ "SELECT name FROM people WHERE ", deep }));
        try bounded.expect(null, try std.mem.concat(arena_state.allocator(), u8, &.{ "SELECT name FROM people WHERE rowid = 7 OR (", deep, ")" }));
    }
}

test "damage: a long text that is computed many times is not kept each time" {
    try withUsualStack(runLongTexts);
}

fn runLongTexts() !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    var bounded: Bounded = undefined;
    try bounded.init(azito.evaluate.max_held);
    defer bounded.deinit();
    // Every value that is computed here has this text in it.
    const text = try nested(arena_state.allocator(), "", "x", 100_000, "", "", "");
    const of_text = try std.mem.concat(arena_state.allocator(), u8, &.{ "SELECT '", text, "' AS z FROM people " });
    // Each part needs a long text, but not for longer than it takes to compute the part.
    for ([_]struct { []const u8, []const u8, usize, []const u8, []const u8, []const u8 }{
        .{ "'x'", "||z", 900, "", "", " IS NOT NULL" },
        // Calls inside of calls.
        .{ "length(", "upper(", 900, "z", ")", ")" },
        .{ "length(", "replace(replace(", 450, "z", ", 'x', 'y'), 'y', 'x')", ")" },
        .{ "length(", "CAST(trim(", 450, "name||z", ") AS TEXT)", ")" },
        .{ "length(", "coalesce(NULL, 'x'||", 450, "z", ")", ")" },
        .{ "", "name||z = (", 900, "1", ")", " IS NOT NULL" },
        // Lists and branches.
        .{ "1 IN (", "name||z, ", 20_000, "1", "", ")" },
        .{ "1 IN (", "'x'||z, ", 5_000, "1", "", ")" },
        .{ "1 IN (", "upper(name||z), ", 3_000, "1", "", ")" },
        .{ "CASE ", "WHEN name||z = 1 THEN 0 ", 10_000, "", "", "ELSE 1 END" },
        .{ "CASE 1 ", "WHEN name||z THEN 0 ", 3_000, "", "", "ELSE 1 END" },
        .{ "", "CASE name||z WHEN 1 THEN 0 ELSE ", 900, "1", " END", "" },
        .{ "coalesce(", "nullif(name||z, name||z), ", 999, "1", "", ")" },
        .{ "max(", "name||z, ", 999, "1", "", ") IS NOT NULL" },
        .{ "(1", " AND name||z IS NOT NULL", 900, "", "", ") IS TRUE" },
        .{ "", "name||z NOT LIKE 'a' AND ", 900, "1", "", "" },
        // Values that the rowid is compared with.
        .{ "rowid IN (", "'1'||z, ", 5_000, "1", "", ")" },
        .{ "(rowid = 1", " OR rowid = '1'||z", 900, "", "", ")" },
    }) |case| {
        const start, const before, const count, const middle, const after, const tail = case;
        const condition = try nested(arena_state.allocator(), start, before, count, middle, after, tail);
        try bounded.expect(null, try std.mem.concat(arena_state.allocator(), u8, &.{ of_text, "WHERE rowid = 1 AND ", condition }));
    }
    // The other clauses compute their expressions in the same way.
    const list = try nested(arena_state.allocator(), "1 IN (", "name||z, ", 3_000, "1", "", ")");
    for ([_][]const []const u8{
        &.{ of_text, "WHERE rowid = 1 ORDER BY ", list },
        &.{ of_text, "WHERE rowid = 1 GROUP BY name, ", list, " HAVING ", list, " ORDER BY sum(", list, ")" },
    }) |parts| try bounded.expect(null, try std.mem.concat(arena_state.allocator(), u8, parts));
    // Each function needs another text.
    var calls: std.ArrayList(u8) = .empty;
    try calls.appendSlice(arena_state.allocator(), of_text);
    try calls.appendSlice(arena_state.allocator(), "GROUP BY 1 + 1 HAVING 1 IN (1");
    for (0..2_000) |i| try calls.print(arena_state.allocator(), ", sum(name||z||{d})", .{i});
    try calls.append(arena_state.allocator(), ')');
    try bounded.expect(null, calls.items);
}

test "damage: long texts that are kept from one row to the next are refused above a limit" {
    try withUsualStack(runKeptTexts);
}

fn runKeptTexts() !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bounded: Bounded = undefined;
    // `Bounded` has room for the rest: what an arena allocates before it is needed, and the trees.
    try bounded.init(16 * 1024 * 1024);
    defer bounded.deinit();
    // The table has four rows. This makes 256 KiB, 4 MiB, and 32 MiB for each of them.
    const small = try nested(arena, "", "hex(", 17, "'xx'", ")", "");
    const large = try nested(arena, "", "hex(", 21, "'xx'", ")", "");
    const too_large = try nested(arena, "", "hex(", 24, "'xx'", ")", "");
    // The same with a long text in the statement and many places that use it.
    const text = try nested(arena, "'", "x", 100_000, "", "", "'");
    const z = try std.mem.concat(arena, u8, &.{ "SELECT ", text, " AS z FROM people " });
    var columns: std.ArrayList(u8) = .empty;
    var maxima: std.ArrayList(u8) = .empty;
    var joined: std.ArrayList(u8) = .empty;
    var different: std.ArrayList(u8) = .empty;
    var extremes: std.ArrayList(u8) = .empty;
    for (0..700) |i| {
        if (i < 60) try columns.print(arena, ", upper(hex(hex(hex(hex(hex(hex(hex(hex(hex(hex(hex(hex(hex(name || 'xxxxxxx'))))))))))))))", .{});
        try maxima.print(arena, ", max(name||z||{d})", .{i});
        try joined.print(arena, ", group_concat(z||{d})", .{i});
        try different.print(arena, ", count(DISTINCT name||z||{d})", .{i});
        try extremes.print(arena, ", min(z||{d})", .{i});
    }
    for ([_]struct { ?anyerror, []const []const u8 }{
        .{ null, &.{ "SELECT ", small, " FROM people ORDER BY age" } },
        .{ null, &.{ "SELECT DISTINCT name || ", small, " FROM people" } },
        .{ null, &.{ "SELECT count(*) FROM people GROUP BY name || ", small } },
        .{ null, &.{ "SELECT max(", small, "), group_concat(", small, "), count(DISTINCT name || ", small, ") FROM people" } },
        // Without anything that is kept, only the values of one row count.
        .{ null, &.{ "SELECT ", large, " FROM people" } },
        .{ null, &.{ "SELECT name FROM people WHERE ", large, " <> name" } },
        .{ error.TooBig, &.{ "SELECT ", too_large, " FROM people" } },

        .{ error.TooBig, &.{ "SELECT ", large, " FROM people ORDER BY age" } },
        .{ error.TooBig, &.{ "SELECT name FROM people ORDER BY name || ", large } },
        .{ error.TooBig, &.{ "SELECT DISTINCT name || ", large, " FROM people" } },
        .{ error.TooBig, &.{ "SELECT DISTINCT name || ", large, " FROM people ORDER BY age" } },
        .{ error.TooBig, &.{ "SELECT count(*) FROM people GROUP BY name || ", large } },
        .{ error.TooBig, &.{ "SELECT group_concat(", large, ") FROM people" } },
        .{ error.TooBig, &.{ "SELECT max(", large, "), min(", large, "), max(name || ", large, "), min(name || ", large, ") FROM people" } },
        .{ error.TooBig, &.{ "SELECT count(DISTINCT name || ", large, ") FROM people" } },
        .{ error.TooBig, &.{ "SELECT name, max(", large, ") FROM people GROUP BY name || rowid" } },
        // With a limit, only the rows that are given are kept.
        .{ null, &.{ "SELECT ", large, " FROM people ORDER BY age LIMIT 1" } },

        .{ null, &.{ "SELECT 1", columns.items, " FROM people" } },
        .{ error.TooBig, &.{ "SELECT 1", columns.items, " FROM people ORDER BY age" } },
        .{ error.TooBig, &.{ "SELECT DISTINCT 1", columns.items, " FROM people" } },
        .{ error.TooBig, &.{ z, "GROUP BY 1 + 1 HAVING 1 IN (1", maxima.items, ")" } },
        .{ error.TooBig, &.{ z, "GROUP BY 1 + 1 HAVING 1 IN (1", joined.items, ")" } },
        .{ error.TooBig, &.{ z, "GROUP BY 1 + 1 HAVING 1 IN (1", different.items, ")" } },
        .{ error.TooBig, &.{ z, "GROUP BY rowid + 0 HAVING 1 IN (1", extremes.items, ")" } },
    }) |case| {
        try bounded.expect(case[0], try std.mem.concat(arena, u8, case[1]));
        // Nothing of it is left, so the next statement has the whole limit again.
        try bounded.expect(null, "SELECT DISTINCT name, count(*) FROM people GROUP BY name ORDER BY age");
    }
}

test "damage: the rows of every table can be kept as they are, however small the limit is" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rows: usize = 0;
    for (try fixtures_tests.listFixtures(arena)) |fixture| {
        errdefer std.debug.print("{s}.db\n", .{fixture.name});
        rows += try expectKept(arena, try fixture.read(arena, "db"));
    }
    try testing.expect(rows > 1000);
}

test "damage: long values of many rows can be kept as they are, however small the limit is" {
    try oracle.forEach(struct {
        fn run(space: Workspace, sqlite3: oracle.Sqlite3) !void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            // 150 groups with two rows each. The values take about 3 MB.
            const bytes = try createDatabase(arena, space, sqlite3,
                \\CREATE TABLE t(a INT, first TEXT, second BLOB, z TEXT);
                \\WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 300)
                \\INSERT INTO t SELECT i % 150, i || hex(zeroblob(1500)), zeroblob(4000), hex(zeroblob(2000)) || i FROM n;
            );
            try testing.expect(try expectKept(arena, bytes) > 1000);
        }
    }.run);
}

/// Checks that statements which keep the rows of the tables in `bytes`, but compute nothing from them, have the same answer with a small
/// limit as with the usual one. Returns how many rows they gave.
fn expectKept(arena: Allocator, bytes: []const u8) !usize {
    var sample: Sample = undefined;
    try sample.init(bytes);
    defer sample.deinit();
    const file = WatchedLock.wrap(sample.raw);
    const db: *azito.Database = try .open(testing.allocator, file, .{});
    defer db.close();
    // Room for what is there before the first row, such as the first step in which a list grows. That depends on the CPU.
    const small: *azito.Database = try .open(testing.allocator, file, .{ .max_held = 16 * 1024 });
    defer small.close();
    var rows: usize = 0;
    for (try db.entries()) |entry| {
        if (entry.object != .table) continue;
        const columns = (try db.table(entry.name)).columns();
        for ([_][]const u8{
            "SELECT * FROM \"{t}\" ORDER BY \"{z}\" DESC, \"{a}\"",
            "SELECT DISTINCT * FROM \"{t}\"",
            "SELECT DISTINCT * FROM \"{t}\" ORDER BY \"{z}\"",
            "SELECT \"{a}\", \"{z}\", count(*) FROM \"{t}\" GROUP BY \"{a}\", \"{z}\"",
            "SELECT max(\"{z}\"), min(\"{a}\"), group_concat(\"{z}\"), count(DISTINCT \"{z}\") FROM \"{t}\"",
            // Columns that are neither a key nor in a function. With a `max`, a group takes them from more than one row.
            "SELECT \"{z}\", count(*) FROM \"{t}\" GROUP BY \"{a}\"",
            "SELECT \"{z}\", count(*) FROM \"{t}\" GROUP BY \"{a}\" ORDER BY count(*) DESC, \"{a}\"",
            "SELECT *, count(*) FROM \"{t}\" GROUP BY \"{a}\"",
            "SELECT DISTINCT *, count(*) FROM \"{t}\" GROUP BY \"{a}\" ORDER BY \"{z}\" DESC, \"{a}\"",
            "SELECT *, max(\"{z}\") FROM \"{t}\" GROUP BY \"{a}\" HAVING \"{z}\" IS NOT 5 ORDER BY \"{z}\"",
            "SELECT *, max(\"{z}\") FROM \"{t}\"",
        }) |form| {
            var sql: []const u8 = form;
            for ([_][]const u8{ "{t}", "{a}", "{z}" }, [_][]const u8{ entry.name, columns[0].name, columns[columns.len - 1].name }) |mark, name| {
                sql = try std.mem.replaceOwned(u8, arena, sql, mark, name);
            }
            errdefer std.debug.print("{s}\n", .{sql});
            const expected: Answer = try .of(db, sql);
            // UTF-16 is not supported.
            if (expected.refusal) |err| try testing.expectEqual(error.Unsupported, err);
            rows += expected.rows;
            try testing.expectEqualDeep(expected, try Answer.of(small, sql));
        }
    }
    return rows;
}

test "damage: the deepest statements are answered with a usual stack, and deeper ones are refused" {
    try withUsualStack(runDeepStatements);
}

fn runDeepStatements() !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bounded: Bounded = undefined;
    try bounded.init(azito.evaluate.max_held);
    defer bounded.deinit();
    const max_depth = azito.sql_expression.max_depth;
    // Each of them adds 1 to the depth.
    for ([_][2][]const u8{
        .{ "NOT ", "" },               .{ "- ", "" },                      .{ "~", "" },                     .{ "", " + 1" },                         .{ "1 + (", ")" },
        .{ "", " || 'x'" },            .{ "'x' || (", ")" },               .{ "", " AND 1.5" },              .{ "1.5 AND (", ")" },                   .{ "", " OR 0.0" },
        .{ "", " = 1" },               .{ "", " IS 1" },                   .{ "", " IS TRUE" },              .{ "", " ISNULL" },                      .{ "", " COLLATE nocase" },
        .{ "CAST(", " AS TEXT)" },     .{ "", " LIKE 1" },                 .{ "1 LIKE 2 ESCAPE (", ")" },    .{ "abs(", ")" },                        .{ "max(1, ", ", 2)" },
        .{ "coalesce(NULL, ", ")" },   .{ "", " IN (1, 2)" },              .{ "1 IN (2, ", ")" },            .{ "", " IN ()" },                       .{ "", " BETWEEN 0 AND 1" },
        .{ "1 BETWEEN 0 AND (", ")" }, .{ "CASE ", " WHEN 1 THEN 2 END" }, .{ "CASE WHEN ", " THEN 2 END" }, .{ "CASE WHEN 0 THEN 1 ELSE ", " END" },
    }) |form| {
        errdefer std.debug.print("{s}1{s}\n", .{ form[0], form[1] });
        _ = arena_state.reset(.retain_capacity);
        // Below `z`, there is another tree that is as deep.
        const of_table = try nested(arena, "SELECT ", form[0], max_depth - 1, "age", form[1], " AS z FROM people");
        const again = try nested(arena, "(", form[0], max_depth - 2, "z", form[1], ")");
        const total = try nested(arena, "sum(", form[0], max_depth - 3, "age", form[1], ")");
        const too_deep = try nested(arena, "SELECT ", form[0], max_depth, "1", form[1], "");
        for ([_][]const []const u8{
            &.{of_table},
            &.{ of_table, " WHERE ", again },
            &.{ of_table, " WHERE rowid = ", "1 AND ", again },
            &.{ of_table, " ORDER BY ", again, ", ", again },
            &.{ of_table, " GROUP BY z, ", again },
            &.{ of_table, " GROUP BY z HAVING ", again, " AND ", again },
            &.{ "SELECT DISTINCT ", total, ", ", total, " FROM people GROUP BY name HAVING ", total, " IS NOT NULL ORDER BY ", total },
        }) |parts| {
            const sql = try std.mem.concat(arena, u8, parts);
            const answer: Answer = try .of(bounded.db, sql);
            errdefer std.debug.print("{t}: {s}\n", .{ answer.refusal orelse error.None, sql[0..@min(sql.len, 40)] });
            // The values of some of them are refused, but not the statement for its size.
            if (answer.refusal) |err| switch (err) {
                error.IntegerOverflow, error.InvalidEscape => {},
                else => return error.UnexpectedError,
            };
        }
        try bounded.expect(error.TooDeep, too_deep);
        try bounded.expect(error.TooDeep, try nested(arena, "SELECT 1 LIMIT ", form[0], max_depth - 1, "1", form[1], ""));
    }
}

test "damage: SELECTs deep in each other are answered with a usual stack, and deeper ones are refused" {
    try withUsualStack(runDeepSelects);
}

fn runDeepSelects() !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    var bounded: Bounded = undefined;
    try bounded.init(azito.evaluate.max_held);
    defer bounded.deinit();
    const deepest = azito.sql_select.max_select_depth;
    const row = "SELECT age AS a, rowid AS b FROM people";
    // What is around each `SELECT`, and the innermost one.
    for ([_][3][]const u8{
        .{ "SELECT * FROM (", row, ")" },
        .{ "SELECT * FROM ((((", row, "))))" },
        .{ "SELECT a + 1 AS a, b FROM (", row, ") WHERE a IS NOT 1" },
        .{ "SELECT a + a AS a, a || b AS b FROM (", "SELECT 0 AS a, '' AS b FROM people", ") WHERE b IS NOT 1" },
        .{ "SELECT DISTINCT * FROM (", row, ")" },
        .{ "SELECT a, max(b) AS b FROM (", row, ") GROUP BY a" },
        .{ "SELECT * FROM (", row, ") LIMIT 3" },
        .{ "SELECT * FROM (", row, ") WHERE a LIMIT 3 OFFSET 0" },
        .{ "SELECT * FROM (", row, ") ORDER BY b DESC, a LIMIT 9" },
        .{ "SELECT * FROM (", row, ") UNION ALL SELECT 1, 2" },
        .{ "SELECT 1, 2 UNION SELECT * FROM (", row, ")" },
        .{ "SELECT 1, 2 EXCEPT SELECT * FROM (", row, ") ORDER BY 1" },
        .{ "SELECT x.age AS a, y.b FROM people x LEFT JOIN (", row, ") y ON y.b = x.rowid AND y.b < 3" },
        .{ "SELECT x.age AS a, y.b FROM people x FULL JOIN (", row, ") y ON y.b = x.rowid WHERE y.b < 3" },
        .{ "SELECT x.age AS a, y.b FROM people x CROSS JOIN (", "SELECT DISTINCT age AS a, rowid AS b FROM people", " LIMIT 9) y ON y.b = x.rowid" },
    }) |form| {
        errdefer std.debug.print("{s}{s}\n", .{ form[0], form[2] });
        for ([_]struct { usize, ?anyerror }{ .{ 1, null }, .{ 40, null }, .{ deepest, null }, .{ deepest + 1, error.TooDeep }, .{ 9_000, error.TooDeep } }) |case| {
            _ = arena_state.reset(.free_all);
            const sql = try nested(arena_state.allocator(), "", form[0], case[0], form[1], form[2], "");
            const answer: Answer = try .of(bounded.db, sql);
            // At most 64 tables can be joined, also if they come from `SELECT`s that are in each other.
            if (case[0] > 40 and case[1] == null) if (answer.refusal) |err| if (err == error.TooManyTables) continue;
            try testing.expectEqual(case[1], answer.refusal);
        }
    }
    // Statements that never end.
    for ([_][]const u8{ "SELECT * FROM (", "SELECT 1 UNION SELECT 1 FROM people, (" }) |part| for ([_]usize{ deepest, 9_000 }) |count| {
        _ = arena_state.reset(.free_all);
        try bounded.expect(if (count > deepest) error.TooDeep else error.Syntax, try nested(arena_state.allocator(), "", part, count, "", "", ""));
    };
}

test "damage: many and wide SELECTs in a FROM are answered or refused with limited memory" {
    try withUsualStack(runWideSelects);
}

fn runWideSelects() !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bounded: Bounded = undefined;
    try bounded.init(azito.evaluate.max_held);
    defer bounded.deinit();
    const wide = try nested(arena, "SELECT ", "1, ", 1_999, "age", "", " FROM people");
    const named = try nested(arena, "SELECT ", "1 AS a, ", 1_999, "1 AS a", "", "");
    // The `DISTINCT` keeps its tables from being counted outside.
    const beside = try nested(arena, "SELECT DISTINCT 1 FROM (SELECT 1)", ", (SELECT 1)", 63, "", "", "");
    for ([_]struct { ?anyerror, []const u8 }{
        .{ null, beside },
        .{ error.TooManyTables, try nested(arena, "SELECT 1 FROM (SELECT 1 FROM (SELECT 1)", ", (SELECT 1)", 63, "", "", "), people") },
        .{ null, try nested(arena, "", "SELECT * FROM (", 40, wide, ")", "") },
        .{ null, try nested(arena, "", "SELECT DISTINCT * FROM (", 40, wide, ")", "") },
        .{ error.StatementTooLarge, try nested(arena, "", "SELECT * FROM (", 300, wide, ")", "") },
        .{ null, try nested(arena, "", "SELECT * FROM (", 2, named, ")", "") },
        // 60 `SELECT`s, each of which has 60 in its own `FROM`.
        .{ null, try nested(arena, "SELECT 1 FROM ", try std.mem.concat(arena, u8, &.{ "(", beside, "), " }), 50, "(SELECT 1)", "", "") },
        .{ error.StatementTooLarge, try nested(arena, "SELECT 1 FROM (SELECT 1 FROM ", try std.mem.concat(arena, u8, &.{ "(", beside, "), " }), 60, "(SELECT 1)", "", try std.mem.concat(arena, u8, &.{ "), ", try nested(arena, "", try std.mem.concat(arena, u8, &.{ "(", beside, "), " }), 60, "(SELECT 1)", "", "") })) },
        .{ null, try nested(arena, "SELECT * FROM (SELECT 1 AS a", " UNION ALL SELECT age FROM people", 499, "", "", ") WHERE a > 9") },
        .{ error.TooManySelects, try nested(arena, "SELECT * FROM (SELECT 1 AS a", " UNION ALL SELECT age FROM people", 500, "", "", ") WHERE a > 9") },
        // Each condition is computed in each of the `SELECT`s too.
        .{ null, try nested(arena, "SELECT * FROM (SELECT 1 AS a UNION ALL SELECT age FROM people) WHERE a IN (", "1, ", 30_000, "2", "", ")") },
        .{ null, try nested(arena, "SELECT * FROM (SELECT DISTINCT age AS a FROM people) WHERE a > 1", " AND a <> 2", 900, "", "", "") },
        .{ error.TooManyTables, try nested(arena, "SELECT 1 FROM (SELECT 1 FROM people", ", people", 62, "", "", "), people, people") },
    }, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        try bounded.expect(case[0], case[1]);
    }
}

test "damage: long and deep joins are refused with a usual stack and limited memory" {
    try withUsualStack(runJoins);
}

fn runJoins() !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    var bounded: Bounded = undefined;
    try bounded.init(azito.evaluate.max_held);
    defer bounded.deinit();
    const from = "SELECT 1 FROM ";
    const deepest = azito.sql_expression.max_depth - 1;
    // How many times a part is there, how the statement ends, and what is around the part.
    for ([_]struct { usize, ?anyerror, []const u8, []const u8, []const u8, []const u8, []const u8 }{
        .{ 100_000, error.TooManyTables, from, "a,", "a", "", "" },
        .{ 20_000, error.TooManyTables, from ++ "a", " NATURAL LEFT JOIN a", "", "", "" },
        .{ 20_000, error.TooManyTables, from ++ "a", " JOIN a ON 1", "", "", "" },
        .{ 63, null, "SELECT * FROM people", " NATURAL FULL JOIN people", "", "", "" },
        .{ 64, error.TooManyTables, "SELECT * FROM people", " NATURAL FULL JOIN people", "", "", "" },
        .{ 40_000, null, from ++ "people a JOIN people b USING (", "name,", "name", "", ")" },
        .{ 40_000, null, from ++ "people a LEFT JOIN people b USING (", "name,", "name", "", ")" },
        .{ 40_000, null, from ++ "people a RIGHT JOIN people b USING (", "name,", "name", "", ")" },
        .{ 100_000, error.Syntax, from ++ "a ", "LEFT ", "JOIN b", "", "" },
        // Parentheses that change nothing, and those that never end.
        .{ 100_000, null, from, "(", "people", ")", "" },
        .{ 100_000, error.Unsupported, from ++ "a, ", "(", "b, c", ")", "" },
        .{ 300_000, error.Syntax, from, "(", "", "", "" },
        .{ 50_000, error.Syntax, from, "a JOIN (", "", "", "" },
        .{ 50_000, error.Syntax, from, "(", "a", ") b", " c d" },
        // One join in another.
        .{ deepest, error.Unsupported, from, "a JOIN (", "b, c", ")", "" },
        .{ deepest + 1, error.TooDeep, from, "a JOIN (", "b, c", ")", "" },
        .{ 30_000, error.TooDeep, from, "a JOIN (", "b, c", ")", "" },
        .{ deepest, error.Unsupported, from, "(", "b, c", ") d JOIN e", "" },
        .{ 30_000, error.TooDeep, from, "(", "b, c", ") d JOIN e", "" },
    }) |case| {
        const count, const expected, const head, const before, const middle, const after, const tail = case;
        _ = arena_state.reset(.free_all);
        try bounded.expect(expected, try nested(arena_state.allocator(), head, before, count, middle, after, tail));
    }
    // Each of these names stands for the columns of all 64 tables.
    _ = arena_state.reset(.free_all);
    const arena = arena_state.allocator();
    const joins = try nested(arena, " FROM people", " NATURAL FULL JOIN people", 63, "", "", "");
    try bounded.expect(error.StatementTooLarge, try nested(arena, "SELECT 1 IN (", "name,", 40_000, "name", "", try std.mem.concat(arena, u8, &.{ ")", joins })));
    const pairs = try nested(arena, " JOIN people USING (", "name,", 40_000, "name", "", ") FULL JOIN people");
    try bounded.expect(error.TooManyTables, try std.mem.concat(arena, u8, &.{ "SELECT 1", joins, " NATURAL FULL JOIN people" }));
    try bounded.expect(error.StatementTooLarge, try std.mem.concat(arena, u8, &.{ "SELECT 1", joins, pairs }));
}

test "damage: long joins are answered with a usual stack and limited memory" {
    try withUsualStack(runLongJoins);
}

fn runLongJoins() !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    var bounded: Bounded = undefined;
    try bounded.init(azito.evaluate.max_held);
    defer bounded.deinit();
    const two = "SELECT a.name FROM people a JOIN people b ON ";
    // How many times a part is there, and what is around the part.
    for ([_]struct { usize, []const u8, []const u8, []const u8, []const u8, []const u8 }{
        // As many tables as there can be.
        .{ 63, "SELECT 1 FROM people", " JOIN people ON 0", "", "", "" },
        .{ 63, "SELECT count(*) FROM people a", " JOIN people ON a.age > 1000", "", "", "" },
        .{ 63, "SELECT 1 FROM people", " LEFT JOIN people ON 0", "", "", "" },
        .{ 63, "SELECT * FROM people", " NATURAL LEFT JOIN people", "", "", "" },
        .{ 63, "SELECT 1 FROM people", " RIGHT JOIN people ON 0", "", "", "" },
        .{ 63, "SELECT 1 FROM people", " FULL JOIN people ON 0", "", "", "" },
        .{ 63, "SELECT * FROM people", " NATURAL FULL JOIN people", "", "", "" },
        // Each condition needs both tables, and is computed for each pair of rows.
        .{ 900, two ++ "1", " AND a.name || 'x' <> b.name", "", "", "" },
        .{ 20_000, two ++ "a.name IN (", "b.name || 'x', ", "1", "", ")" },
        .{ 900, two ++ "(a.age = 1", " OR b.age = a.age + 1", "", "", ")" },
        .{ 20_000, two ++ "b.rowid IN (", "1, ", "2", "", ")" },
        .{ 900, two ++ "b.rowid = a.rowid", " AND b.rowid = a.rowid + 0", "", "", "" },
        .{ 900, two ++ "b.rowid = 1", " AND b.rowid = a.rowid + 0", "", "", "" },
        .{ 20_000, "SELECT a.name FROM people a LEFT JOIN people b ON b.rowid IN (", "1, ", "2", "", ")" },
        // Whether the `WHERE` leaves out the row of NULLs depends on every part of it.
        .{ 900, "SELECT a.name FROM people a LEFT JOIN people b ON 1 WHERE (b.age = 1", " OR b.age = a.age + 1", "", "", ")" },
    }) |case| {
        const count, const head, const before, const middle, const after, const tail = case;
        _ = arena_state.reset(.free_all);
        try bounded.expect(null, try nested(arena_state.allocator(), head, before, count, middle, after, tail));
    }
}
